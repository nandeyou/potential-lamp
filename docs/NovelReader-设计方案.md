# NovelReader 设计方案

> 个人自用 · iOS 16+ · SwiftUI 原生 · 本地优先 · 系统 TTS 听书
>
> 版本：v0.1 设计稿 ｜ 日期：2026-12-28 ｜ 状态：待确认第 0 节问题后进入 M1。本稿不包含可编译业务代码。

---

## 0. 开工前的 5 个问题（本稿已按默认假设展开）

| # | 问题                              | 本稿默认假设                                                                                                      | 如果你选另一项，影响什么                                                               |
| - | ------------------------------- | ----------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| 1 | **iOS 16 是硬门槛吗？**               | 是，部署目标 iOS 16.0。因此**不用 SwiftData**（需 iOS 17），改用 **SQLite + GRDB**；UI 用 `ObservableObject`，不用 `@Observable`。 | 若可提到 iOS 17+，存储可换 SwiftData、状态可换 Observation；但本方案仍可直接用于 17+。               |
| 2 | **首版阅读版式：滚动、分页，还是两者都做？**        | 首版只做**垂直滚动**；分页列为 P1。滚动模式下段落定位与 TTS 同步最稳，也最省工期。                                                             | 若首版必须分页，M3 要增加排版/分页缓存/字符偏移映射，工期与测试量明显上升。                                   |
| 3 | **书源格式是否要兼容现成格式（如 Legado/阅读）？** | 只做本稿定义的 **NovelReader v1 最小子集**，不承诺兼容任何第三方格式；后续可加适配器。                                                       | 若需兼容某个现成格式，需先给定样例与目标版本，并额外评估 JS/规则函数等不可直接映射的能力。                            |
| 4 | **要不要支持 HTTP 明文站点？**            | **只支持 HTTPS**，不打开 `NSAllowsArbitraryLoads`；HTTP 源在导入/校验/请求阶段明确报错。                                           | 若你有自有 HTTP 域名，需在 `Info.plist` 给该域名加 ATS 例外并重新构建；任意 HTTP 源只能全局放开 ATS，安全性变差。 |
| 5 | **签名方式：免费个人 Team 还是付费开发者账号？**   | 按**免费个人 Team 可跑通**设计（每 7 天需重签一次）；兼容付费账号（1 年）。听书验收必须用**真机**。                                                 | 付费账号只影响重签频率与 TestFlight 可选性，不影响架构；免费账号需把“到期重签”写进使用说明。                      |

默认环境：**Xcode 16.x、Swift 5 语言模式、iPhone 竖屏、iOS 16.0+**。下面各节按以上默认值展开。

---

## 1. PRD

### 1.1 产品定位

NovelReader 是一个只给一个人用的本地小说阅读器：用户导入自己**有权访问的公开内容**书源，App 负责搜索、详情、目录、正文解析、按章缓存、滚动阅读和系统 TTS 听书。

- **本地优先**：书架、进度、历史、缓存、书源全部只存本机；无账号、无后端、无统计 SDK。
- **规则可配置**：书源用 JSON 描述，可导入/导出/编辑/测试；规则引擎能力有明确边界。
- **阅读与听书共用一套位置**：章节 + 段落 + 段落内 UTF-16 偏移；退出重开可恢复。
- **v1 的成功标准**：真机完成「导入书源 → 搜索 → 加入书架 → 阅读 → 锁屏听书 → 自动下一章 → 定时停止」全链路；杀掉 App 后位置可恢复；非法书源/坏章节不破坏已有数据；飞行模式下可读、可听已缓存章节。

### 1.2 用户与核心场景

- **通勤/家务听书**：锁屏或戴耳机，后台连续朗读，自动进入下一章，定时 30 分钟停止。
- **睡前阅读**：夜间主题、字号/行距可调，从上次位置继续；读到哪里，就从哪里开始听。
- **离线阅读**：读过的章节自动缓存，地铁/飞行模式可继续读、继续听；缓存有上限可清理。
- **自维护书源**：导入自己编写或获授权的书源，用“测试书源”定位是搜索、详情、目录还是正文规则坏了，直接改 JSON。

### 1.3 功能列表（v1 P0）

以下全部为 P0（v1 必须）。验收口径写在规则里，M1–M5 验收标准与之对应。

#### 书架

| 编号    | 功能     | 规则与验收口径                                                                                      |
| ----- | ------ | -------------------------------------------------------------------------------------------- |
| SH-01 | 书架列表   | 固定按 `last_opened_at` 倒序；卡片显示封面、标题、作者、来源、最近阅读时间、阅读进度、听书徽标。空书架显示“导入书源 / 去搜索”引导。                |
| SH-02 | 继续阅读   | 点卡片进入阅读器并恢复到统一位置；若 TTS 正在播放，先暂停并落盘，再由阅读器写新位置。                                                |
| SH-03 | 删除书籍   | 二次确认；删除 Book 并级联 Chapter、Cache、ReadingProgress、ListeningProgress、ReadingHistory；清理本地封面；不可恢复。 |
| SH-04 | 书源缺失兜底 | 书源被删除后书仍保留并显示“书源已删除 · 仅可读缓存”；已缓存章节可读，未缓存章节给出明确错误，不崩溃。                                        |

#### 书源管理

| 编号    | 功能      | 规则与验收口径                                                                                                             |
| ----- | ------- | ------------------------------------------------------------------------------------------------------------------- |
| SR-01 | 列表与启用开关 | 显示名称、id、域名、启用状态、最近测试结果。`enabled` 只影响聚合搜索；已加入书架的书仍可用该源直连拉取章节。                                                        |
| SR-02 | 导入 JSON | 支持单个书源对象，或批量包 `{format, version, sources[]}`；文件 ≤ 2 MB、单次 ≤ 100 个源。先做 Schema 校验再做语义校验，预览后确认；重复 id 只允许“替换/取消”；失败不写库。 |
| SR-03 | 导出 JSON | 单个或全部，导出规范化 JSON；用系统文件导出或复制到剪贴板，**不联网**；导出前提示 `headers` 可能含 Cookie/Token 等敏感信息。                                     |
| SR-04 | 编辑书源    | 等宽字体 JSON 编辑器 + 格式化/校验/保存；校验失败不可保存、不覆盖原数据；错误信息带 JSON Pointer 路径。                                                    |
| SR-05 | 删除书源    | 二次确认；书源删除后书籍 `source_id` 置空，书籍/章节/缓存/进度保留；之后重新导入同 id **不自动重挂**旧书。                                                   |
| SR-06 | 测试书源    | 输入示例关键词（默认“测试”），依次跑：搜索 → 第一条详情 → 目录 → 第一章正文；分步展示耗时、数量、错误；只写回 `last_tested_*`，不写书籍/章节/缓存；全程遵守该源限速。                   |
| SR-07 | 错误呈现    | 校验错误按 JSON Pointer 定位（如 `/rules/toc/url`）；测试报告可展开错误摘要；日志不打印正文与敏感请求头值。                                               |

#### 搜索

| 编号    | 功能     | 规则与验收口径                                                               |
| ----- | ------ | --------------------------------------------------------------------- |
| SE-01 | 关键词与选源 | 搜索 Tab 输入关键词；默认全选已启用源，可手动多选；空关键词不可搜索。                                 |
| SE-02 | 聚合搜索   | 选中的源并发请求，全局并发 ≤ 3，单源遵守 `minIntervalMs`；每完成一个源就更新该源结果；单个源失败不影响其他源；可取消。 |
| SE-03 | 结果字段   | 每条显示书名、作者（空显示“未知作者”）、来源名、最新章节（搜索规则未配置或为空显示“—”）。点击进入详情。                |
| SE-04 | 每源状态   | 每源显示：搜索中 / 成功 N 条 / 无结果 / 超时 / 被拒绝 / 需要登录或验证码 / 解析失败 / XPath 未启用。     |
| SE-05 | 只取第一页  | v1 不做搜索翻页、不做搜索结果持久化；退出搜索页即丢弃结果。                                       |

#### 详情

| 编号    | 功能   | 规则与验收口径                                                                                          |
| ----- | ---- | ------------------------------------------------------------------------------------------------ |
| DE-01 | 加载   | 先请求详情页，用 `tocUrl` 再请求目录；任意一步失败可单独重试。封面异步加载，失败用占位图。                                               |
| DE-02 | 展示   | 封面、书名、作者、来源、简介、目录预览（前 20 章 + 总章数）。目录未成功时不显示可用的“加入书架”。                                            |
| DE-03 | 加入书架 | 单事务写入 Book + Chapters；按 `(source_id, detail_url)` 幂等；已存在则直接打开已有书详情；成功后主按钮变为“开始阅读”（听书入口在阅读器与目录内）。 |
| DE-04 | 字段兜底 | 详情书名/作者为空时用搜索结果回填；简介为空显示“暂无简介”；`tocUrl` 解析为空视为失败，不静默使用空目录。                                       |

#### 目录

| 编号    | 功能      | 规则与验收口径                                                                       |
| ----- | ------- | ----------------------------------------------------------------------------- |
| TO-01 | 章节列表    | 虚拟化列表，显示序号、标题、缓存标记（已缓存 / 失败 / 未缓存）；缓存状态随读写实时刷新。                               |
| TO-02 | 跳转阅读    | 点击章节关闭目录并进入阅读器，定位到该章开头；若 TTS 正在播放，先暂停并落盘再跳转。                                  |
| TO-03 | 从本章开始听书 | 章尾“听”按钮：从该章开头构建队列并播放（M4 完成）；阅读器同步定位到章首并跟随。                                    |
| TO-04 | 刷新目录    | 重新拉取目录，按 URL upsert 章节并保留已有章节 ID/缓存；移除已消失章节；若当前进度章节被删，回退到最近索引并提示；TTS 播放中禁用刷新。 |
| TO-05 | 规模      | 1000+ 章目录可流畅滚动；v1 目录不翻页，规则要求目录在单页内完整返回。                                       |

#### 阅读

| 编号    | 功能    | 规则与验收口径                                                                                                                                          |
| ----- | ----- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| RD-01 | 滚动阅读  | 垂直滚动，段落级 `LazyVStack`；v1 不做分页。                                                                                                                   |
| RD-02 | 排版与主题 | 字号 14–32（默认 18）；行距 1.2–2.0（默认 1.6）；主题：纸白 / 护眼黄 / 豆沙绿 / 夜间黑；可跟随系统或手动指定；立即生效并持久化。                                                                  |
| RD-03 | 章节切换  | 章首/章末有上一章、下一章；到边界禁用并提示；切章保存当前进度；未缓存自动拉取并缓存；失败显示章级错误面板，可重试或回目录。                                                                                   |
| RD-04 | 进度    | 进入恢复统一位置；滚动停止约 0.5 秒、退出阅读器、切章、进后台时保存（章节 ID、序号、首个可见段落、手动阅读 offset=0）；同时更新 `ReadingProgress.lastMode=read`、`Book.last_opened_at`、`ReadingHistory`。 |
| RD-05 | 听书联动  | 顶部“听当前”从当前首个可见段落开头开始；播放时当前段高亮，默认自动滚动跟随（可关）；手动滚动只停止跟随、不暂停朗读；手动切章/目录跳转必须先暂停 TTS。                                                                   |
| RD-06 | 缓存    | 正文成功解析后自动缓存；下一章预取默认开启（接近章末触发）；失败/空内容/疑似拦截页不缓存；失败给出明确原因。                                                                                          |
| RD-07 | 离线    | 命中缓存则无网络可读；未命中且离线时显示离线错误与重试；书源已删除的书按 SH-04 处理。                                                                                                   |

#### 听书

| 编号    | 功能       | 规则与验收口径                                                                               |
| ----- | -------- | ------------------------------------------------------------------------------------- |
| LS-01 | 三个入口     | 阅读器“听当前”（首个可见段开头）、目录章尾“听”（本章开头）、书架/迷你播放器“继续听书”（统一位置所在句的开头）。                           |
| LS-02 | 播放控制     | 播放 / 暂停 / 继续 / 停止；上一章 / 下一章；迷你播放器（Tab 栏上方，全 Tab 可见）+ 全屏播放器（封面、书名、章节名、状态、语速、音色、定时、停止）。 |
| LS-03 | 语速       | 0.5x–2.0x，步进 0.05，默认 1.0x；按书记忆，新书继承全局默认。                                              |
| LS-04 | 音色       | 只列系统当前可用的中文音色（`zh-*`，优先 `zh-CN`）；显示名称、语言、系统质量；按书保存选择；无可用中文音色时禁用播放并给出系统设置指引。           |
| LS-05 | 自动下一章    | 当前章读完自动加载下一章并继续；有预取；下一章加载失败时停在当前章末尾并进入错误态，可重试，不丢位置。                                   |
| LS-06 | 后台/锁屏/耳机 | 锁屏和切后台持续朗读；锁屏与控制中心显示书名、章节名、播放状态；响应播放/暂停/上一章/下一章及耳机单击/双击/三击；不支持锁屏拖动进度。                 |
| LS-07 | 定时停止     | 15 / 30 / 60 分钟与取消；到点立即暂停并记录原因；加载中到点则取消加载并暂停；暂停期间计时继续，到点只清定时；恢复播放时清除已到点的定时。           |
| LS-08 | 中断处理     | 来电/其他 App 抢占、耳机拔出/蓝牙断开、媒体服务重置、音频会话激活失败均不崩溃，按第 4.7 节矩阵处理。                              |
| LS-09 | 进度同步     | 与阅读共用统一位置；播放时写位置、退出重开显示暂停态迷你播放器并恢复到所在句开头；**启动后绝不自动播放**。                               |
| LS-10 | 停止与生命周期  | 停止会清队列、取消定时、清 Now Playing、停用音频会话、隐藏播放器但保留位置；杀进程后播放停止，位置保留。                            |
| LS-11 | 错误       | 无语音、音频会话失败、下一章加载失败、合成启动超时等都要有可操作提示与重试；不静默失败。                                          |

#### 历史、缓存与设置

| 编号    | 功能      | 规则与验收口径                                                                   |
| ----- | ------- | ------------------------------------------------------------------------- |
| HC-01 | 最近阅读    | 每本书一行，按最近阅读/听书时间倒序；显示书名、章节名、时间、来源；点击打开该书并恢复到统一位置；支持清空历史（不影响书架和进度）。        |
| HC-02 | 缓存统计与清理 | 显示总章节数与占用；按书显示缓存章节数与占用；支持清除单本/全部缓存；清除后章节状态变未缓存、进度保留；清当前正在读/听的书需确认。        |
| HC-03 | 缓存上限    | 默认上限 100 MB，可设 50 / 100 / 300 MB；超限按 LRU 淘汰，当前打开的书最后淘汰；单章正文过大（> 2 MB）不缓存。 |
| HC-04 | 设置      | 阅读默认值、听书默认值、缓存上限、清历史、清缓存、合规声明与版本信息。                                       |

### 1.4 页面流程

#### 信息架构

```
启动（无登录页，直接进书架）
└─ RootView（TabView + 全局迷你播放器）
   ├─ 书架 ──► 阅读器（垂直滚动）
   │           ├─ 目录（章节列表 / 缓存状态 / 从本章听）
   │           ├─ 阅读设置（字号 / 行距 / 主题）
   │           └─ 听书面板 ──► 迷你播放器 ──► 全屏播放器（语速 / 音色 / 定时 / 停止）
   ├─ 搜索 ──► 搜索结果 ──► 书籍详情 ──► 加入书架 ──► 书架
   ├─ 书源 ──► 导入 / 编辑 / 校验 / 测试报告
   └─ 设置 ──► 历史与缓存 / 阅读设置 / 听书设置 / 合规说明
```

#### 关键流程

**A. 导入并测试书源**

1. 书源 Tab → `+` → 选择 JSON 文件或粘贴 JSON。
2. L1（JSON Schema）+ L2（语义）校验 → 预览（名称、id、域名、启用状态、规则引擎类型）。
3. id 冲突时仅“替换 / 取消”；确认后原子写库。
4. 进入“测试书源”，输入示例关键词 → 依次执行 搜索 → 首条详情 → 目录 → 首章正文。
5. 查看分步报告；失败时按 JSON Pointer 与阶段修改 JSON，再校验/保存/测试；需要搜索时打开启用开关。

**B. 搜索 → 详情 → 加入书架**

1. 搜索 Tab 输入关键词，默认全选启用源 → 开始搜索；各源状态与结果流式出现。
2. 点某条结果 → 详情页：先加载详情，再用 `tocUrl` 加载目录；目录预览前 20 章。
3. 点“加入书架” → 单事务写 Book + Chapters（封面异步缓存）→ 按钮变为“开始阅读”。

**C. 阅读与进度**

1. 书架点卡片（或详情点“开始阅读”）→ 用 `ReadingProgress` 定位到章节 + 段落，必要时先拉取并缓存正文。
2. 滚动阅读；接近章末时预取下一章；手动切章/章末按钮切换。
3. 滚动停止、切章、退出、进后台时保存；书架卡片、历史同步更新。

**D. 听书**

1. 从三个入口之一启动 → 激活音频会话 → 取缓存正文或拉取并缓存 → 构建分段队列 → 从定位所在句开头播放。
2. 锁屏/后台继续；锁屏与控制中心操作通过远程命令回到 TTSController；耳机按键映射同一组命令。
3. 章末自动下一章；到全书末尾进入“已听完”。
4. 定时到点/暂停/停止/中断按第 4 节状态机处理；每次状态变化与关键节点都落盘。

**E. 清理**

- 删除书源：书保留，`source_id=NULL`，仅缓存可读。
- 删除书：级联删除章节/缓存/进度/历史/封面。
- 清缓存：只删 Cache 与对应章节缓存状态，不动进度与书架。
- 清历史：只删 ReadingHistory，不动书架与进度。

### 1.5 非目标（明确不做）

- 账号、登录、注册、后端、多用户、分享、社区、评论、付费、内购、推荐系统、云同步、多端同步、上架 App Store。
- 绕过付费墙、DRM、登录、验证码、反爬限制；不实现验证码识别、代理轮换、Cookie 窃取、请求签名破解。
- WebView/JS 渲染书源；搜索翻页；目录翻页；正文内图片/漫画阅读；网络 TTS、音频文件合成/导出、语音克隆、付费音色购买。
- 兼容 Legado/阅读等第三方书源格式；批量下载整本小说；iCloud 同步（数据默认排除出系统备份，见 2.1）。
- iPad 专门适配、横屏、分屏、自定义字体导入（v1 仅 iPhone 竖屏；系统 Dynamic Type 用于 UI，正文用自定字号）。

### 1.6 非功能需求

| 类别   | 要求                                                                                                       |
| ---- | -------------------------------------------------------------------------------------------------------- |
| 性能   | Release 配置、iPhone 11 及以上：冷启动到书架可交互 ≤ 2 秒；打开已缓存章节 ≤ 300 ms 出现正文；正文就绪后 TTS 首句启动 ≤ 1 秒；聚合搜索按源流式更新，不等待最慢的源。  |
| 可靠性  | 所有多表写入使用事务；WAL 模式；听书位置最多丢约 2 秒（崩溃/强杀时），正常暂停/停止/切章不丢；不因单个坏章节/坏书源崩溃。                                       |
| 限额   | HTTP 响应体 ≤ 5 MB；单章清洗后正文 > 2 MB 不缓存；单次导入 ≤ 2 MB / 100 个源；正则表达式 ≤ 1024 字符；`clean` ≤ 30 条；`headers` ≤ 20 个。 |
| 兼容性  | iOS 16.0+，iPhone 竖屏，Xcode 16.x；支持深色模式；不依赖 iOS 17 API（`@Observable`、SwiftData 等）。                         |
| 可访问性 | 图标按钮提供 VoiceOver 标签；点击区域 ≥ 44 pt；UI 支持 Dynamic Type；正文使用阅读设置字号；颜色对比度满足可读性。                               |
| 隐私   | 无第三方统计/崩溃 SDK；除书源请求与封面下载外不发起网络请求；数据库不进入 iCloud 备份；日志不记录正文、Token、Cookie 值。                                |

### 1.7 合规边界

1. App **不内置任何书源与任何正文内容**，只提供 JSON 规则引擎与本地书架。
2. 用户只能导入其有权访问的公开内容书源；首次导入/打开书源页展示责任声明。
3. 遇到 401/403、登录页、验证码、付费提示、Cloudflare 等挑战页时，**只识别并提示，不尝试绕过**；不实现登录流程、验证码识别、JS 挑战执行。
4. 默认强制 HTTPS；只做按源限速与单页请求，不做批量抓取/整本下载。
5. 缓存是“按章阅读/听书”的本地副本，有容量上限与清理入口，不是内容库。

---

## 2. 数据模型

### 2.1 存储选型与文件策略

| 项    | 结论                                                                    | 说明                                                                                                                   |
| ---- | --------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- |
| 数据库  | **SQLite + GRDB.swift**                                               | iOS 16 不可用 SwiftData（iOS 17+ 才有）。GRDB 提供迁移、WAL、事务、`ValueObservation`、Codable Record，且核心逻辑可在 Swift Package 里脱离 UI 单测。 |
| 连接   | `DatabasePool`（WAL）                                                   | 读多写少；听书进度与正文读取可并行。开启 `foreign_keys=ON`、`busy_timeout=5s`、`synchronous=NORMAL`。                                       |
| 文件位置 | `Application Support/NovelReader/novelreader.sqlite`（含 `-wal`/`-shm`） | 目录与文件设置 `.completeUntilFirstUserAuthentication`，保证**锁屏后台朗读时仍可读下一章**；设置 `isExcludedFromBackup = true`，不上 iCloud 备份。   |
| 封面   | `Library/Caches/NovelReader/Covers/`                                  | 系统可回收目录；文件名为封面 URL 的 SHA-256；`Book.cover_path` 只存相对文件名；清缓存/删书时清理。                                                    |
| 偏好   | `UserDefaults`                                                        | 阅读字号/行距/主题、听书默认语速/音色/自动下一章/预取开关、缓存上限。不含敏感数据。                                                                         |
| 敏感数据 | 书源 `headers` 存在 SQLite 内                                              | 属于用户本机数据；数据库保护等级见上；导出/日志提示并脱敏。v1 不引入 Keychain 复杂度。                                                                   |

> 字符位置统一用 **UTF-16 码元偏移**：与 `NSRange`、`AVSpeechUtterance` 的 `willSpeakRangeOfSpeechString` 直接对齐，避免中文、emoji、组合字符下的偏移错位。

### 2.2 ER 图

```mermaid
erDiagram
    BOOK_SOURCE ||--o{ BOOK : "提供规则(删除时置空)"
    BOOK ||--o{ CHAPTER : "包含"
    CHAPTER ||--o| CACHE : "缓存正文"
    BOOK ||--o| READING_PROGRESS : "统一位置"
    BOOK ||--o| LISTENING_PROGRESS : "听书设置+位置镜像"
    BOOK ||--o{ READING_HISTORY : "最近阅读(每书一行)"
```


### 2.3 表结构

约定：ID 为 UUID 字符串；时间为 Unix epoch 秒（REAL）；布尔为 0/1（INTEGER）；枚举用受约束的 TEXT（便于排查问题）。

#### Book（书架条目）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| id | TEXT | PK | UUID |
| source_id | TEXT | NULL，FK → book_source(id) ON DELETE SET NULL | 删除书源后置空 |
| source_name | TEXT | NOT NULL | 加入书架时的书源名快照 |
| detail_url | TEXT | NOT NULL | 规范化后的详情页 URL |
| toc_url | TEXT | NULL | 最近一次成功解析的目录 URL，刷新目录用 |
| title | TEXT | NOT NULL | 书名 |
| author | TEXT | NULL | 作者；可空 |
| intro | TEXT | NULL | 简介（纯文本） |
| cover_url | TEXT | NULL | 原始封面地址 |
| cover_path | TEXT | NULL | 本地封面相对文件名 |
| total_chapters | INTEGER | NOT NULL DEFAULT 0 | 冗余字段，随目录刷新更新 |
| latest_chapter_title | TEXT | NULL | 目录最后一章标题 |
| created_at | REAL | NOT NULL | 加入时间 |
| updated_at | REAL | NOT NULL | 最近更新（详情/目录刷新） |
| last_opened_at | REAL | NULL | 最近阅读或听书时间（书架排序） |

- 唯一约束：`UNIQUE(source_id, detail_url)`；索引：`(last_opened_at DESC)`、`(source_id)`。
- 说明：Book 只保存已加入书架的书；搜索/详情页浏览不落库。

#### BookSource（书源）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| id | TEXT | PK | 来自 JSON 的 `id` |
| name | TEXT | NOT NULL | 展示名 |
| enabled | INTEGER | NOT NULL DEFAULT 1 | 是否参与聚合搜索 |
| schema_version | INTEGER | NOT NULL | 目前为 1 |
| charset | TEXT | NOT NULL | `auto / utf-8 / gbk / gb18030` |
| query_charset | TEXT | NULL | 可选，关键字编码字符集 |
| base_url | TEXT | NOT NULL | 根地址 |
| search_url | TEXT | NOT NULL | 搜索模板 |
| headers_json | TEXT | NOT NULL | 规范化 JSON 对象 |
| request_json | TEXT | NOT NULL | timeout/retries/minIntervalMs/userAgent |
| rules_json | TEXT | NOT NULL | 规范化规则对象（引擎直接解码） |
| raw_json | TEXT | NOT NULL | 规范化后的完整书源（编辑器/导出用） |
| created_at / updated_at | REAL | NOT NULL | |
| last_tested_at | REAL | NULL | 最近测试时间 |
| last_test_ok | INTEGER | NULL | 最近测试是否通过 |
| last_error | TEXT | NULL | 最近测试的错误摘要（不含正文/敏感头） |

- 索引：`(enabled)`。`headers_json / request_json / rules_json` 均由同一个已验证的源对象派生，**同一事务写入**，避免列与 `raw_json` 不一致。

#### Chapter（章节）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| id | TEXT | PK | UUID，目录刷新按 URL 匹配时保持不变 |
| book_id | TEXT | NOT NULL，FK → book(id) ON DELETE CASCADE | |
| idx | INTEGER | NOT NULL | 0 起始的章序 |
| title | TEXT | NOT NULL | 章节名 |
| url | TEXT | NOT NULL | 章节页绝对 URL |
| cache_state | TEXT | NOT NULL DEFAULT 'none' | `none / cached / failed`；`cached` 与 Cache 行一致 |
| cached_chars | INTEGER | NOT NULL DEFAULT 0 | 清洗后正文 UTF-16 长度 |
| cached_at | REAL | NULL | 缓存时间 |
| last_attempt_at | REAL | NULL | 最近一次拉取时间 |
| last_error | TEXT | NULL | 最近一次失败摘要 |

- 唯一约束：`UNIQUE(book_id, idx)`、`UNIQUE(book_id, url)`；索引：`(book_id, idx)`、`(book_id, cache_state)`。
- 说明：`fetching` 只是内存态，不落库；应用重启后不会残留“加载中”。

#### Cache（章节正文缓存）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| chapter_id | TEXT | PK，FK → chapter(id) ON DELETE CASCADE | 一章一行 |
| book_id | TEXT | NOT NULL，FK → book(id) ON DELETE CASCADE | 冗余，便于按书清理/统计 |
| content | TEXT | NOT NULL | 清洗后的纯文本，段落之间用 `\n` 分隔，无 HTML |
| char_count | INTEGER | NOT NULL | UTF-16 长度 |
| byte_size | INTEGER | NOT NULL | UTF-8 字节数（统计与淘汰用） |
| content_hash | TEXT | NOT NULL | 正文 SHA-256，排查缓存损坏/重复 |
| created_at | REAL | NOT NULL | 首次缓存时间 |
| last_accessed_at | REAL | NOT NULL | 命中时更新；LRU 依据 |

- 索引：`(book_id)`、`(last_accessed_at)`。不存原始 HTML：节省空间、避免二次解析不一致；改清理规则后清缓存重取即可。

#### ReadingProgress（统一当前位置）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| book_id | TEXT | PK，FK → book(id) ON DELETE CASCADE | 每书一行 |
| chapter_id | TEXT | NOT NULL | 逻辑引用，不设外键；目录刷新时由应用校正 |
| chapter_index | INTEGER | NOT NULL | 0 起始，便于显示进度与回退 |
| paragraph_index | INTEGER | NOT NULL | 0 起始，指向 `Cache.content` 按 `\n` 切分后的段落 |
| char_offset | INTEGER | NOT NULL DEFAULT 0 | 段落内 UTF-16 偏移；手动阅读时为 0，TTS 时精确到词边界 |
| percent | REAL | NOT NULL DEFAULT 0 | 0…1，按章序 + 章内比例估算 |
| last_mode | TEXT | NOT NULL DEFAULT 'read' | `read / listen` |
| updated_at | REAL | NOT NULL | |

#### ListeningProgress（听书设置 + 位置镜像）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| book_id | TEXT | PK，FK → book(id) ON DELETE CASCADE | 每书一行 |
| chapter_id / chapter_index / paragraph_index / char_offset | TEXT / INTEGER / INTEGER / INTEGER | NOT NULL | 与 ReadingProgress 同一事务同步的位置镜像快照 |
| rate | REAL | NOT NULL DEFAULT 1.0，CHECK 0.5–2.0 | 用户倍速 |
| voice_id | TEXT | NULL | `AVSpeechSynthesisVoice.identifier`；空表示系统默认中文音色 |
| auto_next | INTEGER | NOT NULL DEFAULT 1 | 本章读完是否自动下一章 |
| timer_minutes | INTEGER | NULL，CHECK 15/30/60 | 最近一次选择的定时档位（仅 UI 记忆，不代表正在计时） |
| last_played_at | REAL | NULL | 最近一次实际播放时间 |
| updated_at | REAL | NOT NULL | |

- 说明：**位置唯一事实来源是 ReadingProgress**；ListeningProgress 的定位列是镜像，所有定位写入都走同一仓储方法并在一个事务里同时更新两张表。当前计时截止时间只在内存中，App 被杀后不恢复计时。

#### ReadingHistory（最近阅读，辅助表）

| 字段 | 类型 | 约束 | 说明 |
|---|---|---|---|
| id | TEXT | PK | UUID |
| book_id | TEXT | NOT NULL，FK → book(id) ON DELETE CASCADE | 每书一行（按 book_id 唯一） |
| chapter_id | TEXT | NOT NULL | 最近一次打开/朗读到的章节 |
| chapter_index | INTEGER | NOT NULL | |
| chapter_title | TEXT | NOT NULL | 快照，列表展示避免联表取标题 |
| read_at | REAL | NOT NULL | 最近阅读/听书时间 |

- 唯一约束：`UNIQUE(book_id)`；索引：`(read_at DESC)`。清历史只删本表。

### 2.4 统一位置与写入规则

```swift
struct ReadingLocator: Hashable, Codable, Sendable {
    var chapterID: String
    var chapterIndex: Int
    var paragraphIndex: Int
    var utf16Offset: Int   // 段落内 UTF-16 偏移；手动滚动阅读时为 0
}
```

- **段落定义**：`Cache.content` 是清洗后的纯文本，按 `\n` 切分、去除空行后得到段落数组；`paragraph_index` 是该数组下标，所有模块必须用同一 `Paragraphs` 工具切分，禁止各自 trim/过滤。
- **偏移规整**：读取时 `paragraphIndex = clamp(0..<paragraphCount)`，`utf16Offset = clamp(0...paragraph.utf16.count)`；若章节已不存在，按 `chapter_index` 夹取到最近章节、段落与偏移归零；偏移落在段尾时归到下一段开头（若存在）。
- **百分比**：`within = (前面段落 UTF-16 长度和 + min(offset, 当前段长度)) / max(全章 UTF-16 长度, 1)`；`percent = (chapterIndex + within) / max(totalChapters, 1)`；全书末尾为 1.0。仅用于展示，不是定位依据。

| 事件 | 写入内容（单事务） | 写入方 |
|---|---|---|
| 手动滚动停止（防抖 0.5 s） | ReadingProgress（段落开头 offset=0，mode=read）；ListeningProgress 镜像定位 | 阅读器 |
| 进入/切换章节（手动） | 先暂停 TTS 并等待落盘；再写新位置；更新历史 | 阅读器 |
| TTS 播放推进（节流） | ReadingProgress（mode=listen）+ ListeningProgress 定位 + 设置；Book.last_opened_at、ReadingHistory | TTSController / ProgressRepository |
| TTS 暂停/停止/切章/中断/进后台 | 立即 flush 当前位置与设置 | TTSController |
| 加入书架 | Book + Chapters（幂等；重复则返回已有书）；进度在首次打开时创建 | LibraryService |
| 缓存写入 | Cache upsert + Chapter.cache_state=cached/cached_at/cached_chars | ChapterContentService |
| 清除缓存 | 删 Cache + 对应 Chapter.cache_state=none/cached_at=NULL/cached_chars=0 | CacheService |

**单写者约束**：TTS 只有处于“播放中”才写位置；任何手动导航必须先 `await tts.pauseForNavigation()`（内部停止发声并完成最后一次 flush），再写新位置。TTSController 的节流写任务在暂停返回前必须取消/完成，避免旧位置覆盖新位置。

### 2.5 目录刷新、缓存与删除的语义

**刷新目录（TO-04）**
1. 用 `Book.toc_url` 拉取并解析新目录（播放中禁用；网络阶段不占数据库事务）。
2. 新目录按 URL 去重（保留首次出现），列表顺序即新的 `idx`。
3. 事务内：按 `(book_id, url)` upsert——已存在：保留 `id`、更新 `idx/title`，缓存与进度不动；新 URL：插入新 Chapter；旧目录中已不存在的 URL：删除（级联删其 Cache）。
4. 更新 `Book.toc_url/total_chapters/latest_chapter_title/updated_at`。
5. 校正 ReadingProgress / ListeningProgress / ReadingHistory：若 `chapter_id` 已删，回退到 `min(旧 index, 新总数-1)` 的章节、段落与偏移归零；否则把 `chapter_index` 更新为新序号。
6. 任何一步失败回滚，原目录保持可用。

**缓存写入**
- 拉取 → 解码 → 解析/清洗 → 校验（非空、有效字符 ≥ 20、未命中登录/验证码/付费拦截特征）→ 事务 upsert Cache + 更新 Chapter；失败只更新 `cache_state=failed/last_error/last_attempt_at`，不写 Cache。
- 缓存命中：更新 `last_accessed_at`（异步批量或即时均可，v1 即时写一条轻量 UPDATE）。
- 淘汰：超过上限时按 `last_accessed_at` 升序删，排除当前打开的书，直到低于上限；删 Cache 时同步把对应 Chapter 置 `none`。

**删除与书源失效**
- 删除书源：`Book.source_id` 由外键置 NULL，`source_name` 保留；书仍可读缓存；已加入书架的书在源被禁用时仍可在线拉新章，源被删除后只能读缓存。
- 删除书：级联清理 Chapter/Cache/ReadingProgress/ListeningProgress/ReadingHistory；应用层清理封面文件（外键管不到文件）。
- 缓存清理不影响章节 ID、目录、进度；清历史不影响进度。

### 2.6 迁移与备份

- 使用 GRDB `DatabaseMigrator`，迁移命名 `v1_initial`；每次迁移在事务中执行；测试覆盖“空库 → v1”“v1 数据 → 后续迁移”。
- 启动时可选执行 `PRAGMA quick_check`（仅 DEBUG 或诊断时），失败时提示并保留原文件供导出排查，不自动删库。
- DB 与封面目录设置 `isExcludedFromBackup = true`：换机/恢复设备不会带走数据（与“只存本机”一致）；需要迁移时导出书源 JSON，书架可重新加入（缓存与进度不迁移，v1 不提供整库导出）。

---

## 3. 书源规则与 JSON Schema

### 3.1 设计原则与能力边界

- **自研最小子集**：字段与规则见下；不承诺兼容第三方书源；导入时严格校验、未知字段直接拒绝，避免拼写错误被静默忽略。
- **网络**：全部书源请求与封面下载使用 `URLSession`（async/await），不引入第三方网络库；支持超时、重试、限速、自定义 User-Agent 与请求头。
- **v1 引擎**：CSS（SwiftSoup）、正则（`NSRegularExpression` / ICU）、JSONPath（自实现受限子集）；**XPath 为可选扩展**（系统 libxml2，编译开关 `ENABLE_XPATH_ENGINE` 默认关闭）。
- **明确不支持**：WebView/JS 渲染、JS 计算、登录/验证码/Cookie 自动化、搜索翻页、目录翻页、正文图片/漫画、第三方格式（Legado 等）、动态代理/绕过反爬。
- **只允许 http/https**：任何解析出的 URL 与模板替换结果都要过协议白名单；拒绝 `file:`、`data:`、`javascript:` 等。
- **规则顺序**：搜索/详情/目录均为“先取列表项，再在列表项作用域上取字段”；正文为“先清理，再提取文本，再做文本替换与规范化”。

### 3.2 URL 模板与作用域

| 字段 | 允许变量 | 相对地址解析基准 |
|---|---|---|
| `searchUrl` | `{{keyword}}` | 不允许相对地址，必须是 `http(s)://` 模板 |
| `rules.search.detailUrl` | 无（用提取器；也允许相对/绝对 URL 字符串） | `baseUrl` |
| `rules.detail.coverUrl` | 无 | 详情页最终 URL |
| `rules.detail.tocUrl` | `{{bookUrl}}` | 详情页最终 URL |
| `rules.toc.url` | `{{bookUrl}}` | 目录页最终 URL |
| `rules.content.url`（可选） | `{{bookUrl}}`、`{{chapterUrl}}` | 章节 URL（默认即 `{{chapterUrl}}`） |

- `{{keyword}}`：按 `queryCharset`（缺省规则见 Schema）把关键词转成字节，再做 RFC 3986 百分号编码（空格编码为 `%20`，不把 `+` 当空格）。这样 GBK 站点的中文搜索词也能正确编码。
- `{{bookUrl}}` / `{{chapterUrl}}`：替换为已经解析好的绝对 URL，**不额外编码**（放在 query 里时由规则作者自行考虑）；替换后再次做协议与合法性校验。
- 未知变量、替换后残留 `{{...}}`、解析结果非 http/https → 校验失败或该阶段解析失败。
- 相对地址用 `URL(string:relativeTo:)` 解析；“最终 URL”指跟随重定向后的 `response.url`。

### 3.3 提取器语法

**字符串简写**：`css:<selector>`、`regex:<pattern>`、`jsonpath:<expr>`、`xpath:<expr>`。

**对象形式**：`{"engine": "css|regex|jsonpath|xpath", "expr": "...", "attr": "href", "group": 1, "flags": "imsx"}`。
**管道**：非 URL 字段和 URL 字段都可用数组按顺序执行 1–6 个提取器，前一个输出作为后一个输入；空结果终止并返回空。URL 字段中不带引擎前缀的字符串按“URL 或模板”处理。

| 引擎 | 列表上下文（`search.list` / `toc.list`） | 字段上下文（其余字段） | 选项与语义 |
|---|---|---|---|
| `css` | 返回所有匹配元素，每个元素作为一个 item 作用域 | 取第一个匹配元素：默认“块感知文本”（`<br>` 与块级标签转换为换行并规范化空白）；`attr` 指定时取属性值 | SwiftSoup 选择器；`attr` 仅 css 可用；空匹配 → 空 |
| `regex` | 返回所有匹配（按出现顺序），每个匹配文本作为一个 item | 取第一个匹配的 `group` 捕获组文本 | `group` 默认 0（整个匹配）；`flags` 仅 `i/m/s/x`；输入为当前作用域的文本或序列化 HTML；编译失败 → 校验失败 |
| `jsonpath` | 表达式结果为数组时返回其元素，否则返回单元素列表；item 为 JSON 值 | 取第一个结果；结果必须是标量（字符串/数字/布尔），null/缺失 → 空；对象/数组作为字段值报类型错误 | 仅支持子集：`$`、`.key`、`['key']`、`[n]`、`[*]`、`..key`；不支持过滤表达式、切片、脚本、函数；不支持的语法在校验/测试时报错 |
| `xpath` | 返回所有匹配节点（可选扩展） | 取第一个节点的字符串值 | 仅编译开关开启时可用；关闭时导入可保存但标记“需要 XPath”，测试/搜索返回 `unsupportedEngine` |

- 每条规则字段提取后做首尾空白与零宽字符清理；URL 字段再做解析/模板替换与协议校验。
- 列表为空：搜索 → “无结果”；目录 → 解析失败（不覆盖旧目录）；正文 → 解析失败（不缓存）。


### 3.4 正文清洗与分段输出

对正文页按以下固定顺序执行（与规则中 `clean` 数组的书写顺序无关，规则内同类引擎按书写顺序执行）：

1. **解码**：按 `charset` 解码（`auto` 顺序：BOM → HTTP `Content-Type` → HTML meta → UTF-8 → GB18030；解码失败或 U+FFFD 比例过高时回退重试）。
2. **解析与内置安全清理**：解析为 HTML 文档；删除 `script`、`style`、`noscript`、`template`、`iframe`、`ins`、`svg`、`canvas`、`form`、`button` 及 HTML 注释。内置清理不可关闭。
3. **DOM 清理**：按顺序执行 `clean` 中的 `css` / `xpath` 步骤，删除匹配节点。
4. **正文提取**：在清理后的文档上执行 `content.text` 提取器（支持管道）；CSS 文本提取保留 `<br>` 与块级边界为换行。
5. **文本替换**：按顺序执行 `clean` 中的 `regex` 步骤，对纯文本删除匹配（替换为空串）。
6. **规范化**：`\r\n/\r → \n`；NBSP/零宽字符转空格或删除；每行 trim；连续空行折叠；按 `\n` 切成非空段落数组。
7. **校验**：有效非空白字符 < 20 → `emptyContent` 解析失败；若页面同时命中登录/验证码/付费拦截特征且正文过短 → `accessRestricted`（不绕过，不缓存）；通过后写入缓存。

> 输出：`paragraphs: [String]` 与 `content = paragraphs.joined(separator: "\n")`；阅读、听书、缓存、位置偏移全部以该输出为唯一文本来源。


### 3.5 书源 JSON Schema（完整）

机器可读文件：`docs/schema/book-source.schema.json`（Draft 2020-12）。以下为同一内容的嵌入副本：

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://novelreader.local/schema/book-source-v1.json",
  "title": "NovelReader 书源 v1",
  "description": "NovelReader 个人自用书源的最小规则子集。导入时先通过本 Schema 校验，再执行引擎级校验（前缀、URL 模板变量、regex 编译、表头黑名单等）。本格式不承诺兼容任何第三方书源格式。",
  "type": "object",
  "additionalProperties": false,
  "required": [
    "schemaVersion",
    "id",
    "name",
    "enabled",
    "charset",
    "baseUrl",
    "searchUrl",
    "headers",
    "rules"
  ],
  "properties": {
    "schemaVersion": {
      "const": 1,
      "description": "书源格式版本，目前固定为 1。"
    },
    "id": {
      "type": "string",
      "pattern": "^[a-z0-9][a-z0-9._-]{1,63}$",
      "description": "书源唯一标识；同一 id 再次导入时由用户选择替换或取消。"
    },
    "name": {
      "type": "string",
      "minLength": 1,
      "maxLength": 80,
      "description": "展示名称。"
    },
    "enabled": {
      "type": "boolean",
      "default": true,
      "description": "是否参与聚合搜索与测试。禁用的书源仍可查看、编辑和导出。"
    },
    "charset": {
      "enum": ["auto", "utf-8", "gbk", "gb18030"],
      "description": "响应解码方式。auto 的顺序：BOM → HTTP Content-Type → HTML meta → UTF-8 → GB18030。gbk 在实现上使用 GB18030 解码（超集）。"
    },
    "queryCharset": {
      "enum": ["utf-8", "gbk", "gb18030"],
      "description": "可选。仅用于把 {{keyword}} 做 URL 百分号编码时使用的字符集；缺省时 charset 为 gbk/gb18030 则沿用，否则为 utf-8。"
    },
    "baseUrl": {
      "$ref": "#/$defs/httpUrl",
      "description": "站点根地址，用于解析搜索阶段返回的相对链接。"
    },
    "searchUrl": {
      "type": "string",
      "minLength": 8,
      "maxLength": 2048,
      "pattern": "^https?://[^\\s]+$",
      "description": "搜索地址模板，通常包含 {{keyword}}。关键字按 queryCharset 编码后替换。"
    },
    "headers": {
      "type": "object",
      "maxProperties": 20,
      "description": "附加请求头。键名必须是合法 HTTP token；值不得包含 CR/LF。Host、Content-Length、Connection、Transfer-Encoding 等由运行时拒绝。",
      "propertyNames": {
        "pattern": "^[A-Za-z0-9!#$%&'*+.^_`|~-]+$"
      },
      "additionalProperties": {
        "type": "string",
        "maxLength": 2048,
        "pattern": "^[^\\r\\n]*$"
      }
    },
    "request": {
      "$ref": "#/$defs/request"
    },
    "rules": {
      "$ref": "#/$defs/rules"
    }
  },
  "$defs": {
    "httpUrl": {
      "type": "string",
      "minLength": 8,
      "maxLength": 2048,
      "pattern": "^https?://[^\\s]+$"
    },
    "request": {
      "type": "object",
      "additionalProperties": false,
      "description": "单书源网络策略；缺省值由运行时补齐。",
      "properties": {
        "timeoutSeconds": {
          "type": "integer",
          "minimum": 5,
          "maximum": 60,
          "default": 15
        },
        "retries": {
          "type": "integer",
          "minimum": 0,
          "maximum": 3,
          "default": 1,
          "description": "仅对超时、连接错误、5xx 等瞬态错误重试；不重试 4xx 或解析失败。"
        },
        "minIntervalMs": {
          "type": "integer",
          "minimum": 0,
          "maximum": 10000,
          "default": 1000,
          "description": "同一书源两次请求之间的最小间隔（含搜索、详情、目录、正文、测试）。"
        },
        "userAgent": {
          "type": "string",
          "minLength": 1,
          "maxLength": 512,
          "pattern": "^[^\\r\\n]+$",
          "description": "可选。若 headers 中也提供 User-Agent，则以 headers 为准。"
        }
      }
    },
    "rules": {
      "type": "object",
      "additionalProperties": false,
      "required": ["search", "detail", "toc", "content"],
      "properties": {
        "search": {
          "$ref": "#/$defs/searchRules"
        },
        "detail": {
          "$ref": "#/$defs/detailRules"
        },
        "toc": {
          "$ref": "#/$defs/tocRules"
        },
        "content": {
          "$ref": "#/$defs/contentRules"
        }
      }
    },
    "searchRules": {
      "type": "object",
      "additionalProperties": false,
      "required": ["list", "name", "author", "detailUrl"],
      "properties": {
        "list": {
          "$ref": "#/$defs/extractor",
          "description": "在搜索响应根上取列表项；每项作为后续字段的作用域。"
        },
        "name": {
          "$ref": "#/$defs/field"
        },
        "author": {
          "$ref": "#/$defs/field",
          "description": "作者。站点缺失该字段时允许提取为空，UI 显示“未知作者”。"
        },
        "detailUrl": {
          "$ref": "#/$defs/urlField",
          "description": "详情页链接；相对地址按 baseUrl 解析。"
        },
        "latestChapter": {
          "$ref": "#/$defs/field",
          "description": "可选。搜索结果展示的“最新章节”；缺失或为空时 UI 显示“—”。"
        }
      }
    },
    "detailRules": {
      "type": "object",
      "additionalProperties": false,
      "required": ["name", "author", "intro", "coverUrl", "tocUrl"],
      "properties": {
        "name": {
          "$ref": "#/$defs/field"
        },
        "author": {
          "$ref": "#/$defs/field"
        },
        "intro": {
          "$ref": "#/$defs/field"
        },
        "coverUrl": {
          "$ref": "#/$defs/urlField"
        },
        "tocUrl": {
          "$ref": "#/$defs/urlField",
          "description": "目录页链接。目录与详情同页时可写 {{bookUrl}}；相对地址按详情页最终 URL 解析。"
        }
      }
    },
    "tocRules": {
      "type": "object",
      "additionalProperties": false,
      "required": ["list", "name", "url"],
      "properties": {
        "list": {
          "$ref": "#/$defs/extractor",
          "description": "在目录页根上取章节列表项。v1 不自动翻页，一个书源的目录必须在单页内完整返回。"
        },
        "name": {
          "$ref": "#/$defs/field"
        },
        "url": {
          "$ref": "#/$defs/urlField",
          "description": "章节页链接；相对地址按目录页最终 URL 解析。"
        }
      }
    },
    "contentRules": {
      "type": "object",
      "additionalProperties": false,
      "required": ["clean", "text"],
      "properties": {
        "url": {
          "$ref": "#/$defs/urlField",
          "description": "可选，默认 {{chapterUrl}}。仅当正文位于独立页面时覆盖；可用变量：{{bookUrl}}、{{chapterUrl}}。"
        },
        "clean": {
          "type": "array",
          "maxItems": 30,
          "description": "清理规则。css/xpath 步骤在提取正文前删除 DOM 节点；regex 步骤在提取正文后对纯文本执行删除（替换为空串）。三类步骤均按数组顺序在各自阶段执行。",
          "items": {
            "$ref": "#/$defs/cleanRule"
          }
        },
        "text": {
          "$ref": "#/$defs/field",
          "description": "在清理后的正文页上提取正文文本；支持提取器管道。"
        }
      }
    },
    "extractor": {
      "description": "单个提取器：字符串简写（必须带 css:/regex:/jsonpath:/xpath: 前缀）或对象形式。对象形式可指定 attr/group/flags。",
      "oneOf": [
        {
          "$ref": "#/$defs/extractorString"
        },
        {
          "$ref": "#/$defs/extractorObject"
        }
      ]
    },
    "extractorString": {
      "type": "string",
      "minLength": 1,
      "maxLength": 1024,
      "pattern": "^(css|regex|jsonpath|xpath):[\\s\\S]+$"
    },
    "extractorObject": {
      "type": "object",
      "additionalProperties": false,
      "required": ["engine", "expr"],
      "properties": {
        "engine": {
          "enum": ["css", "regex", "jsonpath", "xpath"]
        },
        "expr": {
          "type": "string",
          "minLength": 1,
          "maxLength": 1024
        },
        "attr": {
          "type": "string",
          "minLength": 1,
          "maxLength": 64,
          "pattern": "^[A-Za-z_:][-A-Za-z0-9_:.]*$",
          "description": "仅 css：取属性值而非文本（如 href、src）。"
        },
        "group": {
          "type": "integer",
          "minimum": 0,
          "maximum": 9,
          "description": "仅 regex：捕获组编号，默认 0（整个匹配）。"
        },
        "flags": {
          "type": "string",
          "pattern": "^[imsx]*$",
          "description": "仅 regex：i/m/s/x 标志，不可重复；其他引擎不得提供。"
        }
      }
    },
    "field": {
      "description": "非 URL 字段：单个提取器或按顺序执行的提取器管道（1-6 个）。列表上下文中返回全部匹配；字段上下文中取第一个非空结果。",
      "oneOf": [
        {
          "$ref": "#/$defs/extractor"
        },
        {
          "type": "array",
          "minItems": 1,
          "maxItems": 6,
          "items": {
            "$ref": "#/$defs/extractor"
          }
        }
      ]
    },
    "urlField": {
      "description": "URL 字段：提取器、提取器管道，或不带引擎前缀的 URL / 模板字符串。可用变量随字段变化：searchUrl 用 {{keyword}}；detail.tocUrl 用 {{bookUrl}}；toc.url 用 {{bookUrl}}；content.url 用 {{bookUrl}}、{{chapterUrl}}。变量替换后统一解析并只允许 http/https。",
      "oneOf": [
        {
          "$ref": "#/$defs/extractorObject"
        },
        {
          "type": "array",
          "minItems": 1,
          "maxItems": 6,
          "items": {
            "$ref": "#/$defs/extractor"
          }
        },
        {
          "type": "string",
          "minLength": 1,
          "maxLength": 2048,
          "pattern": "^[^\\s]+$"
        }
      ]
    },
    "cleanRule": {
      "description": "清理步骤。css/xpath 删除 DOM 节点；regex 在最终正文纯文本上删除匹配。jsonpath 不适用于清理。",
      "oneOf": [
        {
          "type": "string",
          "minLength": 1,
          "maxLength": 1024,
          "pattern": "^(css|regex|xpath):[\\s\\S]+$"
        },
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["engine", "expr"],
          "properties": {
            "engine": {
              "enum": ["css", "regex", "xpath"]
            },
            "expr": {
              "type": "string",
              "minLength": 1,
              "maxLength": 1024
            },
            "flags": {
              "type": "string",
              "pattern": "^[imsx]*$",
              "description": "仅 regex 可用。"
            }
          }
        }
      ]
    }
  }
}
```

### 3.6 示例书源（占位，仅演示格式）

机器可读文件：`docs/schema/book-source.example.json`。`books.example.com` 是保留示例域名，不能实际访问；示例同时演示 JSONPath 搜索、CSS 详情/目录/正文、`{{keyword}}`/`{{bookUrl}}`/`{{chapterUrl}}` 三种模板与两种清理步骤。

```json
{
  "schemaVersion": 1,
  "id": "example-public",
  "name": "示例公开书源（占位，仅演示格式）",
  "enabled": true,
  "charset": "utf-8",
  "queryCharset": "utf-8",
  "baseUrl": "https://books.example.com",
  "searchUrl": "https://books.example.com/api/search?q={{keyword}}",
  "headers": {
    "Accept": "application/json, text/html;q=0.9, */*;q=0.5"
  },
  "request": {
    "timeoutSeconds": 15,
    "retries": 1,
    "minIntervalMs": 800,
    "userAgent": "NovelReader/1.0 (personal reader)"
  },
  "rules": {
    "search": {
      "list": "jsonpath:$.data.items[*]",
      "name": "jsonpath:$.title",
      "author": "jsonpath:$.author",
      "detailUrl": "jsonpath:$.url",
      "latestChapter": "jsonpath:$.latestChapter"
    },
    "detail": {
      "name": "css:h1.book-title",
      "author": "css:.book-meta .author",
      "intro": "css:.book-intro",
      "coverUrl": {
        "engine": "css",
        "expr": "img.book-cover",
        "attr": "src"
      },
      "tocUrl": "{{bookUrl}}"
    },
    "toc": {
      "list": "css:#toc li.chapter",
      "name": "css:a",
      "url": {
        "engine": "css",
        "expr": "a",
        "attr": "href"
      }
    },
    "content": {
      "url": "{{chapterUrl}}",
      "clean": [
        "css:aside.ad, div.ad, script, style",
        {
          "engine": "regex",
          "expr": "请收藏本站[^\\n]*",
          "flags": "i"
        }
      ],
      "text": "css:#chapter-content"
    }
  }
}
```

### 3.7 导入、导出、校验与测试

**导入格式**
- 单源：一个符合 Schema 的对象。
- 批量：`{"format":"novelreader.sources","version":1,"exportedAt":"2026-12-28T00:00:00Z","sources":[<单源>, ...]}`；逐项校验，任一项失败则整批不导入，并返回所有失败项与 JSON Pointer。

**校验层级**
- **L1 Schema**：JSON 语法、类型、必填、`additionalProperties:false`、枚举、长度、正则、HTTP 头格式（拒绝 CR/LF）、`clean` 不允许 jsonpath 等。
- **L2 语义**：
  - 提取器前缀合法；对象形式不出现与引擎无关的选项（`attr` 仅 css、`group/flags` 仅 regex）。
  - `regex` 可编译且 flags 合法；`xpath` 在引擎关闭时标记但不阻止保存（测试会失败）。
  - URL 模板变量属于 3.2 表且替换后为 http/https；**默认构建（严格 HTTPS 模式）**下 L2 拒绝任何 `http://` 的 `baseUrl`、`searchUrl` 或提取结果，并提示“当前构建仅支持 HTTPS”。仅当用户确有自有 HTTP 域名、已在 `Info.plist` 为该域名加 ATS 例外并开启 `ALLOW_INSECURE_HTTP_SOURCES` 构建开关重新编译时，才允许该域名的 HTTP 源。
  - 请求头黑名单：拒绝 `Host`、`Content-Length`、`Connection`、`Transfer-Encoding`、`Proxy-Connection`；`headers.User-Agent` 优先于 `request.userAgent`。
  - `request` 缺省值：`timeoutSeconds=15`、`retries=1`、`minIntervalMs=1000`。
- **L3 测试**：不自动执行；用户显式触发。

**测试书源（SR-06）**
- 输入示例关键词，默认“测试”，取搜索第一页第一条结果，再走详情 → 目录 → 第一章正文；最多 4 次请求，全部经同一限速器。
- 输出步骤报告：`搜索：N 条，耗时`、`详情：书名/作者/简介/封面是否非空`、`目录：N 章`、`正文：有效字符数、清理后段落数`；失败则指出阶段、错误类型与可操作建议。
- 只更新书源的测试字段，不写 Book/Chapter/Cache；不改启用状态。

**导出**
- 单源导出规范化后的单源对象；全部导出使用批量包（`sources` 按 `id` 升序）。
- 导出前提示 `headers` 可能含敏感信息；日志中禁止输出这些值。

### 3.8 校验记录与 v1 不支持项

- 已用 `jsonschema 4.26`（Draft 2020-12）验证：Schema 自身通过 `check_schema`；示例书源 0 错误；未知顶层字段、非法 charset、非法 id、CRLF 头、clean 中的 jsonpath、未知 engine、缺少必填字段、未知规则字段、空管道、额外 request 字段、非法 flags 等 11 类非法样例全部被拒绝。
- v1 不支持：搜索翻页、目录翻页、JS/WebView、登录态流程、验证码、第三方格式兼容、JSONPath 过滤器/切片、XPath 默认启用、正文内图片下载。

---

## 4. 听书模块设计

### 4.1 范围与约束

- 只用系统 `AVSpeechSynthesizer` 朗读清洗后的纯文本；不接网络 TTS、不合成/导出音频文件、不做语音克隆、不售卖音色。
- 系统 TTS 无法精确 seek，也无法预知每句真实时长：进度以“章节 + 段落 + 段落内 UTF-16 偏移”为准；锁屏进度条为估算值，不可拖动。
- 必须真机验收：模拟器的后台音频、锁屏、电话中断、耳机路由与真机差异大。

### 4.2 组件与职责

```
UI：阅读器（跟随高亮）· 迷你播放器 · 全屏播放器
        │ 用户意图（start/pause/resume/stop/next/previous/setRate/setVoice/setTimer）
        │ @Published：state / currentLocator / currentSection / progress
        ▼
TTSController（@MainActor, ObservableObject, AVSpeechSynthesizerDelegate）
  ├─ SpeechQueueBuilder / TextSegmenter（NovelKit，纯逻辑，可单测）
  ├─ ChapterContentService（NovelKit actor：缓存命中 / 拉取 / 解析 / 缓存 / 预取）
  ├─ AudioSessionCoordinator（AVAudioSession 配置与中断/路由/重置监听）
  ├─ NowPlayingCoordinator（MPNowPlayingInfoCenter）
  ├─ RemoteCommandCoordinator（MPRemoteCommandCenter）
  ├─ SleepTimer
  └─ ProgressRepository（统一位置与设置落盘，事务；节流合并）
```

| 组件 | 职责 |
|---|---|
| `TTSController` | 唯一持有 `AVSpeechSynthesizer`；播放状态机；队列推进；处理当前 utterance 与代际令牌（generation）；对外暴露意图方法；发布 UI 状态；协调其余组件。 |
| `SpeechQueueBuilder` / `TextSegmenter` | 把章节段落切成 `SpeechSegment`；把统一位置映射到所在段；纯函数、无 AVFoundation 依赖，放 NovelKit 测试。 |
| `ChapterContentService` | 同阅读器共用：命中缓存直接返回；否则经书源引擎拉取/清洗/写缓存；同一章节并发请求合并；提供下一章低优先级预取；返回段落与正文。 |
| `AudioSessionCoordinator` | 启动时配置 `.playback` + `.spokenAudio`；会话激活/停用；监听中断、路由变化、媒体服务重置并回调主 Actor。 |
| `NowPlayingCoordinator` | 更新锁屏/控制中心信息（书名、章节名、封面、播放速率 1/0、估算时长/已播时间）；停止时清空。 |
| `RemoteCommandCoordinator` | 全局注册一次远程命令；按会话状态启用/禁用，并把 `play/pause/toggle/next/previous` 映射为 `TTSController` 意图；禁用 `changePlaybackPosition`。 |
| `SleepTimer` | 以截止时间（wall clock）计时的单一 Task；到点回调；取消/重置；不跨进程恢复。 |
| `VoiceCatalog` | 读取系统中文音色、排序、默认选择、失效回退、无音色判定。 |
| `SpeechRateEstimator` | 根据已完成段的实际耗时与 UTF-16 长度估算每秒字符数，为锁屏时长/已播时间提供近似值；按音色+倍速在当前会话内自适应。 |

### 4.3 文本预处理与分段

输入：`chapter.paragraphs`（与阅读/缓存同一份段落数组）。
输出：按顺序排列的 `SpeechSegment`：

```swift
struct SpeechSegment: Equatable, Sendable {
    let id: Int                 // 本章内序号（0 起始）
    let paragraphIndex: Int
    let range: NSRange          // 段落内 UTF-16 范围（半开区间）
    let text: String            // 必须等于段落子串，禁止改写（否则偏移映射失真）
}
```

**切分规则**
1. 逐段处理，段落之间不合并。
2. 段内先按句末标点切句：`。！？!?…；;`，连续标点与后续右引号/右括号归入同一句；换行本身不进入段内文本。
3. 句子 trim 后长度（UTF-16）> 60 时，继续按子句标点 `，,、：:` 切分；子句仍 > 120 时按字素簇（grapheme cluster）硬切，每块 ≤ 120 个 UTF-16 码元，**不得切断代理对或组合字符**。
4. 只保留 trim 后非空的片段；`range` 用原段落的 UTF-16 下标计算，`text` 是 `range` 的原子串（保留原标点；trim 只影响范围，不改写字符串内部）。
5. 空章节（无段/无片段）视为 `emptyContent` 错误，不进入 TTS 队列。

**位置到片段**：给定 `ReadingLocator`，取 `paragraphIndex` 相同且包含 `utf16Offset` 的第一段（边界归下一段；段尾归下一段开头）；找不到则取该段之后最近一段，再不行取本章第一段。新启动合成器或重启当前段时从该段**开头**读；同一合成会话内 `continueSpeaking()` 可从句中继续。

**章末**：队列读完一章不把下一章一次性全量塞入合成器；一次只保留当前章的片段，下一章在需要时加载。

### 4.4 队列推进与状态机

- **一次只对 `AVSpeechSynthesizer` 提交一个 utterance**。`didFinish` 后才提交下一段，保证暂停、停止、切章、定时、代际判断都围绕唯一的 `currentUtterance`。
- **代际令牌**：每次 start / stop / 切章 / 重读当前段 / 重新加载，`generation += 1`；delegate 回调先比对 `utterance === currentUtterance` 与 generation，不匹配一律忽略。`stopSpeaking(at:.immediate)` 产生的迟到 `didCancel` 不会误推进队列。
- **取消后不并发提交**：`stopSpeaking(.immediate)` 之后不立刻 `speak` 新段；把待读段记为 `pendingUtterance`，在收到 `didCancel` 或主队列下一轮时提交，并在提交前再次校验 generation，避免旧取消与新朗读互相吞掉。
- **Delegate 处理**（统一切到主 Actor）：
  - `didStart`：进入 `.playing`；记录段起始时间（供速率估算）；刷新 Now Playing 与预取检查。
  - `willSpeakRangeOfSpeechString`：把 `range.location` 换算为段内偏移 → 当前位置 = `segment.range.location + range.location`；更新 UI（≤ 4 Hz）与节流落盘。
  - `didFinish`：标记当前段完成；若队列有下一段 → 提交下一段；若为本章最后一段 → 触发 `advanceToNextChapter(auto: true)`。
  - `didCancel`：仅用于清理过渡态；不推进队列。
- **下一章**：`chapters` 为启动会话时的排序快照。`advanceToNextChapter` 先 flush 当前章末尾位置，再置 `.loading`，经 `ChapterContentService` 取下一章（通常命中预取缓存）；成功后构建队列并从段 0 开始。失败则进入 `.failed(.chapterLoad(目标章))`，位置仍停在当前章末尾（不提前写下一章），但失败上下文记住目标章，`retry` 时直接重试目标章；目标章加载成功后才把位置切到目标章开头。
- **预取**：当当前段进入本章后 20%（或剩余 ≤ 10 段）时，若开启了 `auto_next` 且下一章未缓存，发起低优先级预取；失败静默忽略，章末再按需加载并报错。
- **切章**：`nextChapter` / `previousChapter` 总是从目标章开头开始；播放中切章后继续播放，暂停中切章后加载队列并保持暂停（更新位置与 Now Playing，不自动出声）。上一章在第一章时禁用/返回 `.noSuchContent`。
- **预取与后台**：章末/切章在后台触发网络加载时，用 `beginBackgroundTask` 争取完成时间；语音开始或任务结束时立即 `endBackgroundTask`。预取尽量提前，降低章间无声间隙。

**状态定义**

```swift
enum PlaybackState: Equatable {
    case idle
    case loading
    case playing
    case paused(PauseReason)     // .user / .timerFired / .interruption / .routeChanged / .mediaServicesReset
    case finishedBook
    case failed(TTSFailure)      // .noVoice / .audioSession / .chapterLoad(目标章, 原因) / .emptyContent / .synthesisTimeout
}
```

| 当前状态 | 事件 | 动作 | 下一状态 |
|---|---|---|---|
| idle | `start(book, chapter, locator, autoplay)` | 校验书源/章节；激活音频会话；取正文；构建队列；定位段；提交 utterance | loading → playing（或 paused，当 autoplay=false） |
| loading | 内容加载失败 | 落盘原位置；释放背景任务；给出重试 | failed(.chapterLoad) |
| loading | 定时到点 / 用户暂停 / 中断 | 取消加载任务或保留结果；按原因暂停 | paused(对应原因) |
| playing | `pause(.user)` / 定时到点 | `pauseSpeaking(.immediate)`；flush；Now Playing 置暂停；保持会话激活 | paused(.user / .timerFired) |
| playing | 系统中断开始 / 旧音频设备断开 | 记录“中断前在播放”；暂停；flush；更新 UI 与 Now Playing | paused(.interruption / .routeChanged) |
| playing | 当前章最后一段读完，有下一章 | flush；加载/命中下一章；构建队列；回到段 0 | loading → playing |
| playing | 当前章最后一段读完，无下一章 | 位置记为全书末尾；flush；取消定时；进入已完成 | finishedBook |
| playing | `nextChapter` / `previousChapter` | flush；按目标章开头加载；播放中保持继续播放 | loading → playing |
| playing / paused | `stop` | 停止发声；取消加载/定时/预取；flush；停用会话；清 Now Playing | idle |
| paused | `resume` | 确保音频会话已激活；同段 `continueSpeaking()`；返回 false 或会话失效则从定位所在段开头重建 utterance | playing / loading → playing |
| paused | `nextChapter` / `previousChapter` | flush；按目标章开头加载；成功后更新位置与 Now Playing 但不自动出声 | loading → paused |
| paused(.interruption) | 中断结束且带 `.shouldResume`、中断前在播放、用户未手动暂停、定时未到点 | 重新激活会话；尝试 `continueSpeaking()`，失败则从定位段开头重建 | playing；失败 → paused(.interruption) 并提示 |
| failed | `retry` | 按失败上下文重试：自动下一章失败则加载记住的目标章；首章/当前章加载失败则按当前定位重载；成功后从目标章开头或定位段继续 | loading |
| finishedBook | 从目录/书架重新选章 | 重新开始新会话 | loading |
| 任意非 idle | 音频会话激活失败 / 无可用中文音色 | 不崩溃；保留位置与设置；展示可操作错误 | failed |

### 4.5 进度同步与恢复

- **位置换算**：播放位置 = 当前段 `paragraphIndex` + `segment.range.location` + 当前 utterance 内 `willSpeakRange` 的 `location`（均按 UTF-16 码元计；utterance 文本必须与段子串完全一致）。段开始时为 `segment.range.location`；段完成时若还有下一段，直接写下一段开头；整章完成且无下一章时写全书末尾（percent=1.0）。
- **节流**：
  - UI 发布：`willSpeakRange` 高频回调合并到约 0.25 秒一次。
  - 数据库：正在播放时尾随节流约 2 秒写一次；以下时点立即 flush：段开始/结束、暂停、继续、停止、切章、语速/音色变更、定时到点、任何中断/路由变化、App 进后台、远程命令处理完成。
  - 写入统一经 `ProgressRepository.updateLocator(origin: .tts(generation))`，一个事务更新 ReadingProgress、ListeningProgress 定位镜像、Book.last_opened_at、ReadingHistory。暂停时取消尚未执行的尾随写任务，避免旧 generation 覆盖手动阅读的新位置。
- **恢复**：
  - 同进程暂停 → `continueSpeaking()`；若系统已使当前 utterance 失效，则从统一位置所在段的开头重建。
  - 退出重开 → 不自动播放；若书有 ListeningProgress 或 last_mode=listen，显示迷你播放器为暂停态，位置取统一位置；用户点播放后从所在段开头开始（可能重复该句前半，属于系统 TTS 无法 seek 的已知限制）。
  - 强杀时最多丢约 2 秒内的字符进度；恢复时重复当前句，不跳句。
- **阅读器联动**：
  - 阅读器观察 `TTSController.currentLocator`；同书且处于播放/暂停态时，高亮 `paragraphIndex` 对应段落；`followTTS=true`（默认）时自动滚到该段，用户手动滚动后仅把 `followTTS` 置 false（不暂停朗读），显示“回到朗读位置”按钮。
  - 阅读器上的手动章节切换、目录跳转、点击“听当前”都先 `await tts.pauseForNavigation()`：暂停、flush、返回后，再由阅读器写新位置或调用 `start`。因此不会出现 TTS 与阅读同时写位置。
  - 暂停期间用户继续往后读：ReadingProgress 更新；恢复播放时以 ReadingProgress 当前值为准，从所在段开头播放（即“读到哪里，从哪里听”）。
- **目录刷新与听书**：播放中禁用刷新目录；暂停时刷新后，下一次 `resume` 前 TTSController 重新读取章节列表快照并按新的章节索引校正当前定位。

### 4.6 后台音频、锁屏与控制中心

**会话配置**
- Xcode 能力：Background Modes → Audio；`Info.plist` 写入 `UIBackgroundModes = ["audio"]`（无需额外 entitlement 文件、无需麦克风权限）。
- `AVAudioSession`：`setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP, .allowBluetoothHFP])`（HFP 选项用于部分蓝牙耳机/车机；按真机表现取舍）。`.playback` 类别下静音拨片不会静音朗读，符合听书预期。
- `setActive(true)` 在会话启动/恢复时调用；`stop` 时 `setActive(false, options: .notifyOthersOnDeactivation)`；暂停保持激活，以便锁屏“播放”即时恢复。
- 切后台：不停止朗读；`scenePhase == .background` 时立即 flush。若后台正在等待下一章网络加载，使用 `beginBackgroundTask`，语音开始或超时后结束。
- App 被系统/用户杀死：朗读结束；最后持久化位置保留；下次启动恢复为暂停态，不自动播放。

**锁屏/控制中心（`MPNowPlayingInfoCenter`）**

| Now Playing 字段 | 取值 |
|---|---|
| `MPMediaItemPropertyTitle` | 书名 |
| `MPMediaItemPropertyArtist` | 当前章节名（满足“锁屏显示章节名”） |
| `MPMediaItemPropertyAlbumTitle` | 作者或书源名（有作者用作者，否则来源名） |
| `MPMediaItemPropertyArtwork` | 本地封面（无则不给） |
| `MPMediaItemPropertyPlaybackDuration` | 当前章估算秒数 = 本章总 UTF-16 长度 ÷（估算每秒码元 × 用户倍速） |
| `MPNowPlayingInfoPropertyElapsedPlaybackTime` | 已估算秒数（已完成段 + 当前段内偏移换算） |
| `MPNowPlayingInfoPropertyPlaybackRate` | 播放中 `1.0`，暂停/中断/错误 `0.0`（已把倍速折算进时长，故不再填 2.0，避免锁屏进度两倍速前进） |
| `MPNowPlayingInfoPropertyDefaultPlaybackRate` | `1.0` |

- 更新时机：会话开始/章节切换/播放/暂停/继续/中断/停止/语速或音色变更（重新估算时长），以及进度节流更新时。章间 `.loading` 期间保持暂停速率并保留上一章信息，语音真正开始后切到新章节。
- 时长与已播时间是**估算值**，仅用于展示；不提供拖动。章末进入下一章时估算基准重新计算。

**远程命令（`MPRemoteCommandCenter`，全局只注册一次，闭包弱引用捕获控制器）**

| 命令 | 处理 |
|---|---|
| `playCommand` | 会话存在且当前为暂停/已完成/错误态 → `resume()`，返回 `.success`；无会话时命令禁用，handler 返回 `.noActionableItem`。 |
| `pauseCommand` | 播放中 → `pause(.user)`；返回 `.success`。 |
| `togglePlayPauseCommand` | 播放中暂停，否则恢复；用于耳机单击/通用开关。 |
| `nextTrackCommand` | 有下一章：播放中→切到下一章并继续播放；暂停中→加载下一章但保持暂停；无下一章→`.noSuchContent` 且按钮禁用。 |
| `previousTrackCommand` | 有上一章：同上逻辑到上一章开头；无上一章→`.noSuchContent` 且禁用。 |
| `changePlaybackPositionCommand` | `isEnabled = false`（不支持 seek）。 |

- 命令处理器必须在主线程快速返回；耗时加载通过 `TTSController` 异步推进状态。
- 耳机：单击/双击/三击由系统映射到 toggle/next/previous，前提是 App 是当前“正在播放”App（Now Playing 信息与音频会话激活都正确）。
- 停止后清空 `nowPlayingInfo`，并把播放/暂停/上一章/下一章命令置为禁用，避免锁屏残留幽灵控制。
- 蓝牙/耳机拔出依赖路由变化（见 4.7），不依赖远程命令。

### 4.7 中断、路由与生命周期矩阵

| 事件 | 检测 | 处理 | 恢复策略 |
|---|---|---|---|
| 来电 / Siri / 其他 App 抢占音频 | `AVAudioSession.interruptionNotification`，type = `.began` | 记录 `wasPlayingBeforeInterruption`；`pauseSpeaking(.immediate)`；flush；状态 `paused(.interruption)`；Now Playing 速率 0；UI 提示“播放已中断” | 收到 `.ended` 且 options 含 `.shouldResume`、中断前在播放、用户未手动暂停、定时未到点：重新激活会话并 `continueSpeaking()`；失败则从定位段开头重建。**没有 `.shouldResume` 就保持暂停**，等用户点继续。 |
| 中断结束但不自动恢复 | `.ended` 无 `.shouldResume` | 保持 `paused(.interruption)`；更新 UI 为可继续 | 用户点播放 |
| 耳机拔出 / 蓝牙断开 | `routeChangeNotification`，reason = `.oldDeviceUnavailable` | 按 Apple 建议暂停：`pause(.routeChanged)`；flush；Now Playing 速率 0；**不自动恢复** | 用户手动播放；新设备接入不自动出声 |
| 新设备接入 / 路由配置变化 / 类别或覆盖变化 | reason = `.newDeviceAvailable` / `.routeConfigurationChange` / `.categoryChange` / `.override` | 更新路由/Now Playing 展示；若类别被外部改动，下次播放前重新断言 `.playback + .spokenAudio`；不改变播放状态 | 继续；失败时按“会话激活失败”处理 |
| 媒体服务重置 | `AVAudioSession.mediaServicesWereResetNotification` | 标记音频对象失效；flush；重建 `AVSpeechSynthesizer` 与协调器状态 | 若重置前在播放，尝试激活会话并从当前段开头恢复一次；失败则 `paused(.mediaServicesReset)` 并提示，等用户重试 |
| 通话/闹钟打断后 App 在后台 | 中断结束后 App 仍后台但未获 `.shouldResume` | 不自动恢复；保留会话与暂停态 | 锁屏/耳机播放命令或回到 App 继续 |
| 音频会话激活失败 | `setActive(true)` 抛错 | 不进入播放；保留位置；`failed(.audioSession)` + 可操作提示 | 用户点重试/播放时重新激活 |
| 进程被杀/强杀 | 无生命周期回调 | 朗读停止；最后落盘位置保留 | 下次启动恢复暂停态迷你播放器，不自动播放 |
| 低电量/热节流 | 系统行为 | 不主动改变状态；若合成器停止回调，由启动看门狗/用户重试兜底 | 用户继续或重试 |

> 实现注意：通知回调与 AVSpeechSynthesizer delegate 统一切到主 Actor 再改状态；所有异步加载结果回来时先校验 generation/session，再决定是否应用。

### 4.8 定时停止

- 选项：关闭 / 15 / 30 / 60 分钟；选择后以 `deadline = now + minutes` 启动单个计时 Task；再次选择会替换旧计时；界面显示剩余时间（约每 10 秒刷新一次）。
- 到点行为：
  - `.playing`：立即 `pauseSpeaking(.immediate)`，状态 `paused(.timerFired)`，立即 flush 当前字符位置，Now Playing 速率置 0；UI 显示“定时已停止”。
  - `.loading`：取消加载任务（或忽略其结果）→ `paused(.timerFired)`。
  - `.paused`：只清除计时并显示“定时结束”，保持暂停。
  - `.idle / .finishedBook / .failed`：清除计时。
- 暂停时计时继续走壁钟；`stop`、新会话 `start` 重置/携带定时；进程退出后计时不恢复。
- 用户手动暂停后再继续：若定时已触发过，则清除；若尚未到点，计时继续有效，到点仍会暂停。

### 4.9 音色与语速

**音色**
- `VoiceCatalog.reload()` 在 App 启动、进入音色选择页、开始播放时重新读取 `AVSpeechSynthesisVoice.speechVoices()`，筛选 `language` 以 `zh` 开头；按 `zh-CN` 优先、其余中文（如 `zh-TW`、`zh-HK`）在后，再按名称排序；展示名称、语言、系统质量（默认/增强/高级）。只展示系统当前已安装音色，不提供购买/下载引导（下载由用户在系统设置完成）。
- 选择优先级：本书保存的 `voice_id`（仍存在）→ `AVSpeechSynthesisVoice(language: "zh-CN")`（校验为中文）→ 列表首个中文音色 → 无 → `failed(.noVoice)`。
- 无可用中文音色：开始播放前即失败，弹出说明“请到 设置 → 辅助功能 → 朗读内容 → 声音 → 中文 下载音色”；不崩溃、不退回英文朗读。
- 播放中切换音色：暂停态只更新设置；播放中立即重读当前段（从该段开头，更新位置到段首）；不能保留句内位置。
- 保存的音色被删除（系统卸载/换机）：回退到默认中文音色并提示一次，随后写回新 `voice_id`。

**语速**
- 用户倍速 `multiplier ∈ [0.5, 2.0]`，默认 1.0，步进 0.05。
- 映射：`utteranceRate = clamp(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceMaximumSpeechRate)`（默认速率 0.5，范围 0.0…1.0，因此 0.5x → 0.25，2.0x → 1.0）。
- 播放中调整：滑动结束后生效；立即以新语速重读当前段（从段首）；暂停中只保存，下次恢复生效。不同音色/系统版本的实际语速有差异，以真机听感为准。
- 设置写入 `ListeningProgress.rate`；新书继承 UserDefaults 中的全局默认。

### 4.10 错误处理与降级

| 错误 | 触发 | 用户可见行为 | 恢复 |
|---|---|---|---|
| `noVoice` | 无可用中文音色 | 弹窗说明 + 系统设置路径；播放器不进入播放 | 安装音色后重试 |
| `audioSession` | `setActive` 失败 | 提示“无法启用音频播放，可能被其他应用占用”；保留位置 | 点重试 |
| `chapterLoad` | 首章/下一章的网络、解码或解析失败（透传书源错误分类） | 停在当前章末尾（或原位置）；错误面板显示原因与“重试”；自动下一章失败时记住目标章 | 重试目标章/换章/回目录 |
| `emptyContent` | 章节无可朗读片段 | 不缓存；提示解析为空 | 改书源规则/重试 |
| `synthesisTimeout` | `speak` 后约 8 秒未收到 `didStart` | 停止并提示；最多自动重试一次，再失败转错误 | 重试/换音色 |
| 中断未自动恢复 | 4.7 | 播放器保持暂停，显示“已中断，点继续” | 用户点继续 |
| 媒体服务重置 | 4.7 | 尝试恢复一次；失败提示“音频服务已重置” | 用户点重试 |
| 下一章不存在 | 最后一章读完 | 状态 `finishedBook`，进度 100%，播放器显示“已听完” | 从目录选章重新开始 |

所有错误路径都必须保证：不崩溃、不重复提交 utterance、不提前覆盖当前位置、不把坏内容写缓存。

### 4.11 真机验收关注点（对应 M4）

- 锁屏/切后台连续朗读 ≥ 10 分钟；自动跨章 ≥ 3 次。
- 锁屏与控制中心：书名、章节名、播放/暂停状态正确；播放/暂停/上一章/下一章有效；耳机单击/双击/三击有效。
- 来电/Siri/其他音频抢占：按 4.7 暂停与恢复；耳机拔出暂停且不自动恢复；媒体服务重置不崩溃。
- 定时 15/30/60 到点暂停；取消生效；加载中到点也能停。
- 杀进程重开：迷你播放器暂停态、位置所在句正确；不自动播放；阅读器打开在同一位置。

---

## 5. 模块划分与 Xcode 工程目录

### 5.1 分层与依赖规则

- **App 目标（SwiftUI）**：页面、视图模型、播放集成（AVFoundation/MediaPlayer）、主题与共享组件。
- **本地 Swift Package `NovelKit`**：领域模型、SQLite/GRDB 持久化、书源引擎（网络/解码/提取/清洗）、章节内容服务、纯逻辑分段与位置映射。**不依赖 SwiftUI/AVFoundation/MediaPlayer**，可在 macOS 上跑单测（GRDB、SwiftSoup 均支持）。
- 依赖方向：`Features → Playback → NovelKit`；`Playback` 只通过 `ChapterContentService`、`ProgressRepository`、`SpeechCore` 使用 NovelKit；NovelKit 内 `SourceEngine` 不直接依赖 UI 或数据库（由 `ChapterContentService` 编排并写库）。
- 并发：UI 与 `TTSController` 在 `@MainActor`；`RateLimiter`、`ChapterContentService`、`ProgressRepository` 用 actor；数据库读写用 GRDB 异步 API，不阻塞主线程。Swift 5 语言模式 + 显式隔离，避免首版就与 AVFoundation 代理的 Sendable 标注缠斗。

### 5.2 模块职责

| 模块 | 位置 | 职责 |
|---|---|---|
| Domain | NovelKit/Domain | Book、Chapter、BookSource、规则模型、ReadingLocator、进度、缓存条目、错误分类、限额常量。 |
| Persistence | NovelKit/Persistence | `AppDatabase`、`DatabaseMigrator`、各 Repository；事务边界与 `ProgressRepository.updateLocator` 单入口。 |
| SourceEngine | NovelKit/SourceEngine | `SourceValidator`（L1/L2）、`URLTemplateRenderer`、`HTTPClient`、`RequestScheduler`（限速/并发/重试）、`CharsetDecoder`、`HTMLDocument`、`Extractor`（CSS/Regex/JSONPath/XPath 可选）、`ContentCleaner`、`BookSourceEngine`（search/detail/toc/content）、`SourceTester`。 |
| Chapter | NovelKit/Chapter | `ChapterContentService`（缓存优先、single-flight、预取、写缓存）、`CacheService`（统计/清理/LRU）。 |
| SpeechCore | NovelKit/SpeechCore | `Paragraphs`、`TextSegmenter`、`SpeechQueueBuilder`、`SpeechLocatorResolver`、`SpeechRateEstimator`、`SpeechTextExtractor`（对应 3.4 的清洗输出）。 |
| Playback | App/Playback | 4.2 的 TTSController 及各 Coordinator（依赖 AVFoundation/MediaPlayer）。 |
| Features | App/Features | Bookshelf、Search、Sources、BookDetail、TOC、Reader、Listening、HistoryCache、Settings 的 View + ViewModel。 |
| Shared | App/Shared | 错误状态视图、缓存徽标、加载按钮、主题色、格式化工具（时间、大小、进度）。 |

### 5.3 Xcode 工程目录

```
NovelReader/
├── NovelReader.xcodeproj
├── Configs/
│   ├── Shared.xcconfig                 # iOS 16.0, Swift 5 mode, bundle id 前缀等
│   └── Local.example.xcconfig          # DEVELOPMENT_TEAM / BUNDLE_ID 模板（Local.xcconfig 不入库）
├── NovelReader/                        # App target
│   ├── App/
│   │   ├── NovelReaderApp.swift
│   │   ├── AppEnvironment.swift        # DB、SourceEngine、ChapterContentService、TTSController 装配
│   │   └── RootView.swift              # TabView + 迷你播放器 safeAreaInset
│   ├── Features/
│   │   ├── Bookshelf/                  # BookshelfView, BookshelfViewModel, BookCardView
│   │   ├── Search/                     # SearchView, SearchViewModel, SourceStatusChip, SearchResultRow
│   │   ├── Sources/                    # SourceListView, SourceEditorView, SourceImportPreview, SourceTestReportView
│   │   ├── BookDetail/                 # BookDetailView, BookDetailViewModel
│   │   ├── TOC/                        # ChapterListView, ChapterRow, TOCViewModel
│   │   ├── Reader/                     # ReaderView, ReaderViewModel, ReaderSettingsSheet, ReaderTheme
│   │   ├── Listening/                  # MiniPlayerView, NowPlayingView, VoicePickerView, RateControlView, SleepTimerView
│   │   ├── HistoryCache/               # HistoryView, CacheManagerView
│   │   └── Settings/                   # SettingsView, AboutComplianceView
│   ├── Playback/
│   │   ├── TTSController.swift
│   │   ├── AudioSessionCoordinator.swift
│   │   ├── NowPlayingCoordinator.swift
│   │   ├── RemoteCommandCoordinator.swift
│   │   ├── SleepTimer.swift
│   │   ├── VoiceCatalog.swift
│   │   └── SpeechRateEstimator.swift
│   ├── Shared/
│   │   ├── Components/                 # ErrorStateView, CacheBadge, LoadingButton...
│   │   ├── Extensions/
│   │   └── Theme/
│   └── Resources/
│       ├── Assets.xcassets
│       ├── Info.plist
│       └── PrivacyInfo.xcprivacy       # 可选；声明 UserDefaults/文件时间等 Required Reason API
├── Packages/
│   └── NovelKit/
│       ├── Package.swift               # iOS 16 / macOS 13；GRDB.swift、SwiftSoup
│       ├── Sources/NovelKit/
│       │   ├── Domain/                 # Models/, ReadingLocator.swift, AppError.swift, Limits.swift
│       │   ├── Persistence/            # AppDatabase.swift, Migrations.swift, *Repository.swift
│       │   ├── SourceEngine/
│       │   │   ├── SourceValidator.swift, URLTemplateRenderer.swift
│       │   │   ├── HTTPClient.swift, RequestScheduler.swift, CharsetDecoder.swift
│       │   │   ├── HTMLDocument.swift, ContentCleaner.swift, ParagraphNormalizer.swift
│       │   │   ├── Extractors/         # Extractor.swift, CSSExtractor, RegexExtractor, JSONPathExtractor, XPathExtractor(可选)
│       │   │   ├── BookSourceEngine.swift, SourceTester.swift
│       │   │   └── CLibxml2/           # 可选：module.modulemap + systemLibrary target（ENABLE_XPATH_ENGINE 时启用）
│       │   ├── Chapter/                # ChapterContentService.swift, CacheService.swift
│       │   ├── SpeechCore/             # Paragraphs.swift, TextSegmenter.swift, SpeechSegment.swift, SpeechQueueBuilder.swift, SpeechLocatorResolver.swift, SpeechRateEstimator.swift
│       │   └── Support/                # AppPaths.swift, Hashing.swift, OSLog.swift
│       └── Tests/NovelKitTests/
│           ├── Fixtures/               # utf8.html, gbk.html, api.json, toc.html, chapter_ads.html
│           ├── SourceValidatorTests.swift, URLTemplateTests.swift, CharsetDecoderTests.swift
│           ├── ExtractorTests.swift, ContentCleanerTests.swift, SourcePipelineTests.swift
│           ├── RequestSchedulerTests.swift, CacheServiceTests.swift
│           ├── ProgressRepositoryTests.swift, TextSegmenterTests.swift, SpeechQueueBuilderTests.swift
│           └── SpeechRateEstimatorTests.swift
├── NovelReaderUITests/                 # 可选：启动、导入、阅读/听书冒烟
├── docs/
│   ├── NovelReader-设计方案.md
│   └── schema/book-source.schema.json, book-source.example.json
├── README.md                           # 运行、签名、重签、已知限制
└── .gitignore                          # Local.xcconfig、DerivedData、xcuserdata 等
```

### 5.4 关键数据流与并发要点

- **搜索**：`SearchViewModel` → `BookSourceEngine.search(source, keyword)`；`RequestScheduler.reserve(sourceID, minInterval)` 在 actor 内同步计算等待时长并推进下一次可用时间，调用方在 actor 外 sleep 后再发请求（避免 actor 重入导致并发超限）；全局用 TaskGroup + 并发信号量限制 3 个在途请求。
- **章节内容**：`ChapterContentService` actor 内维护 `[chapterID: Task<ChapterContent, Error>]`；缓存命中直接返回并更新 `last_accessed_at`；未命中走 `BookSourceEngine.content`，成功后事务写缓存；同一章并发调用共享同一个 Task；预取用 `.utility` 优先级，失败不抛出给调用方。
- **进度**：阅读器防抖写与 TTS 节流写都进 `ProgressRepository`（actor）；`updateLocator` 强制走“暂停 TTS 再写”的调用协议；数据库层用事务保证两张进度表与历史一致。
- **数据库访问**：Repository 为 `Sendable` 结构体，持有 `DatabasePool`；UI 列表可用 `ValueObservation` 驱动 TOC 缓存徽标/书架进度更新，或页面 `onAppear` 重新查询；v1 以简单可靠为先。
- **错误分类**：NovelKit 定义统一 `AppError`（网络/超时/ATS/HTTP 状态/解码/解析/空内容/访问受限/不支持引擎/校验/存储/TTS），UI 按分类给文案与可重试性，不透传原始堆栈。

### 5.5 工程配置、依赖与测试

- **Targets**：`NovelReader`（App）、`NovelKit`（本地 Swift Package，含测试）、`NovelReaderUITests`（可选）。Deployment Target 16.0；`TARGETED_DEVICE_FAMILY = 1`（iPhone）；仅竖屏；签名 Automatic，Team/Bundle ID 从 `Configs/Local.xcconfig` 注入。
- **能力与 Info.plist**：Background Modes = Audio（`UIBackgroundModes = [audio]`）；`UILaunchScreen`；显示名；不启用 ATS 放宽；不申请麦克风/相册/通知权限；不启用 iCloud、Push、Keychain Sharing 等能力。
- **依赖**：GRDB.swift（7.x，锁定 Package.resolved）、SwiftSoup（2.x）；XPath 可选时加系统库 libxml2（`CLibxml2` systemLibrary + `-lxml2`，仅在 `ENABLE_XPATH_ENGINE` 开启时编译进引擎分支）。不引入网络库、TTS 库、分析 SDK。
- **测试策略**：
  - 单元测试（NovelKit，macOS/模拟器）：Schema/语义校验、URL 模板与 GBK 关键字编码、解码、三引擎提取、清洗管线、限速/重试调度（可注入时钟）、缓存/LRU、进度事务与 TOC 刷新不变量、分段与位置映射、语速映射、估算器。
  - 网络测试用 `URLProtocol` 桩或本地 fixture，不访问真实站点。
  - 集成/真机清单：M4 的第 4.11 节；UI 测试仅冒烟，不试图自动化锁屏/通话。

---

## 6. 里程碑 M1–M5 与验收标准

> 每个里程碑结束应能在真机安装并演示；验收项全部勾选才进入下一里程碑。每个 M 结束打一个 git tag。

### M1 — 工程骨架、本地数据与书源管理

**范围**：Xcode 工程 + `NovelKit` 包 + 四 Tab 壳 + 主题基础；SQLite schema v1 与迁移；各 Repository；书源 Codable/校验/导入/导出/编辑/删除（无网络请求）；测试基础与 fixture 目录。

**交付物**：可运行 App 壳；`AppDatabase` v1；`SourceValidator`；书源列表/编辑器/导入预览/导出；`NovelKitTests` 首批用例；README 骨架。

**验收标准**
- [ ] Xcode 16.x 干净构建通过；在 iOS 16 真机与当前最新 iOS 模拟器启动成功，四 Tab 可切换，空书架引导可见。
- [ ] 导入 `book-source.example.json` 成功并持久化；杀掉重开仍在；启用开关状态持久化。
- [ ] 3.8 所列非法样例全部被拒绝，错误带 JSON Pointer；被拒导入不产生任何数据库变更；批量导入中任一项非法则整批不写入。
- [ ] 导出单个/全部后再导入，规范化结果一致；重复 id 只出现“替换/取消”，替换后原有书籍的 `source_id` 仍有效。
- [ ] 通过测试夹具插入“书源→书→章→缓存/进度/历史”后：删除书源，书保留且 `source_id` 为空、`source_name` 仍在、章节/缓存/进度/历史不变；删除书，书及其全部关联数据（章节、缓存、阅读/听书进度、历史）全部级联删除；外键约束已开启。
- [ ] `quick_check` 通过；数据库文件保护属性为 `.completeUntilFirstUserAuthentication` 且 `isExcludedFromBackup == true`（单测或调试断言验证）。
- [ ] `SourceValidator`、`URLTemplateRenderer`（含 GBK 关键字编码）、Repository 事务/级联测试全部通过。
- [ ] M1 阶段 App 不发起任何网络请求（代码审查/日志确认）。

### M2 — 书源引擎、搜索、详情与目录

**范围**：`HTTPClient`（UTF-8/GBK/GB18030/auto、超时、重试、重定向、响应上限、错误分类）、`RequestScheduler`（单源限速、全局并发 ≤ 3）、CSS/Regex/JSONPath 提取器与 XPath 编译开关骨架、搜索/详情/目录/正文管线、内容清洗与段落规范化、`SourceTester`；搜索页、详情页、目录预览；书源测试报告页。

**交付物**：可用的书源测试链路；搜索/详情/目录 UI；fixture 套件（UTF-8、GBK、JSON API、相对链接、广告章节）；测试报告。

**验收标准**
- [ ] Fixture 套件全绿：覆盖 CSS 文本/属性、正则 group/flags、JSONPath 子集（`$`、`.key`、`['key']`、`[n]`、`[*]`、`..key`）、相对 URL 解析、关键字 GBK 百分号编码、BOM/meta 嗅探、GBK/GB18030 解码、管道与空结果。
- [ ] 用示例源结构对 fixture 走通 搜索→详情→目录→正文：搜索结果含书名/作者/来源/最新章节；详情字段齐全；目录数量正确；正文段落清洗掉脚本/样式/广告行，有效字符达标。
- [ ] 测试书源输出四阶段报告（数量、耗时、失败阶段与原因），且不写 Book/Chapter/Cache；只更新书源测试字段。
- [ ] 超时/5xx 按配置重试并最终失败；404/403/解析失败不重试；取消聚合搜索会取消在途请求且不崩溃；部分源失败时其余结果仍展示。
- [ ] 同一源 5 个并发请求的实际发起间隔不小于 `minIntervalMs`（注入时钟单测 + 时间戳断言）；全局并发不超过 3。
- [ ] HTTP 源在默认构建的 L2 校验阶段被拒绝并提示“仅支持 HTTPS”；绕过校验的 HTTP 请求被 ATS 拦截并归为 `.atsBlocked`（单测）；HTTPS fixture 真机请求成功。
- [ ] 401/403、429、验证码/登录/付费提示页、空选择器、HTML 非预期（JS 占位）均被归入明确错误分类，UI 展示原因，**没有任何绕过逻辑**。
- [ ] 搜索页每源状态正确流转；详情页目录加载失败时禁用加入并给出重试；封面失败用占位图。
- [ ] 章节正文清洗后 < 20 有效字符、命中拦截特征或正文为空时，不写缓存并报对应错误。

### M3 — 书架、阅读器、缓存与历史

**范围**：加入书架事务与幂等、目录刷新、书架/卡片删除、阅读器垂直滚动、排版/主题、统一位置保存与恢复、章节切换、缓存写入/预取、缓存统计/清理/LRU、最近阅读、离线与书源缺失兜底；听书入口先以占位状态展示，M4 接入动作。

**交付物**：完整可用的“搜索→加入书架→阅读→缓存→离线”闭环；位置与缓存测试。

**验收标准**
- [ ] 详情页“加入书架”单事务写入 Book + 全部 Chapter；重复加入不产生重复书，已存在时直接展示“已加入书架”；目录刷新按 URL 保留章节 ID 与缓存，删除消失章节并正确夹取位置。
- [ ] 在任意章节滚动到段落 P 后强杀 App，重开→书架→点书，恢复到同一章同一段；连续 10 个随机位置均通过；切章/退出/进后台也都保存。
- [ ] 字号 14–32、行距 1.2–2.0、四种主题与自动/手动深浅色即时生效并在重开后保留；夜间主题对比度可读，导航栏/状态栏无错色。
- [ ] 飞行模式下：已缓存章节可读；未缓存章节显示离线错误并可重试；缓存徽标与 Cache 行一致。
- [ ] 清除单本/全部缓存后：Cache 行清空、章节状态为未缓存、总占用下降、阅读/听书进度与历史不变；清当前打开的书有确认步骤。
- [ ] 写入超过上限的测试缓存后，LRU 在容差内降到上限以下，当前打开的书最后被淘汰；被淘汰章节状态同步为未缓存。
- [ ] 删除书源后：已缓存书可读并显示“仅可读缓存”，未缓存章节提示书源缺失；从书架删除书后关联数据与封面清理干净。
- [ ] 最近阅读按时间倒序、每书一行；清空历史不影响书架与进度；打开书/切章后历史同步更新。
- [ ] 连续快速滚动、切章 50 次后，数据库最终进度等于最后一次可见段落；无旧写入回滚覆盖；`quick_check` 通过。
- [ ] 1000 章目录夹具可流畅滚动、跳转、显示缓存状态；空/解析失败/超时均展示错误面板而非白屏。

### M4 — 系统 TTS 听书

**范围**：4.2–4.10 全部模块：分段、队列、状态机、语速、音色、自动下一章与预取、后台音频、锁屏/控制中心、耳机命令、定时、中断/路由/媒体重置、统一位置同步、阅读器跟随高亮、迷你/全屏播放器、错误处理。

**交付物**：真机可用的听书全链路；SpeechCore 单测；真机测试记录（设备型号、iOS 版本、音色、结果）。

**验收标准**（除标“单测”外均在真机验证并记录）
- [ ] 三个入口位置正确：阅读器“听当前”从首个可见段开头；目录“听”从章首；书架续听从统一位置所在段开头；启动后不自动播放。
- [ ] 播放/暂停/继续/停止、上一章/下一章、全屏播放器状态与章节显示正确；章末自动进入下一章（连续 ≥ 3 章），到全书末尾进入“已听完”且进度 100%。
- [ ] 下一章无缓存时自动拉取并缓存；断网/解析失败时停在当前章末尾并显示错误与重试，位置不被提前改写，恢复网络后重试成功。
- [ ] 语速 0.5x–2.0x 可调并持久化，2.0x/0.5x 主观速度变化明显且不崩溃；音色列表只含系统中文音色，切换后持久化；无中文音色路径弹出说明（可用删除/无中文音色设备或注入调试开关验证）。
- [ ] 锁屏/切后台连续播放 ≥ 10 分钟不中断；锁屏与控制中心显示书名、章节名、播放/暂停状态；这四类远程命令全部生效；锁屏不出现可拖动进度条。
- [ ] 耳机单击播放/暂停、双击下一章、三击上一章生效（至少一种真无线/有线耳机）。
- [ ] 中断矩阵：来电或 Siri 打断后，带 `.shouldResume` 且中断前在播放则自动恢复；不带则保持暂停；耳机拔出暂停且不自动恢复；媒体服务重置后恢复一次或明确报错；全过程无崩溃、无重复朗读。
- [ ] 定时 15 分钟（30/60 可用同一逻辑验证）到点后暂停，Now Playing 速率变 0；取消/重置有效；加载中到点可停；暂停时到点不自动恢复。
- [ ] 进度同步：听书中的段落高亮与自动滚动正确；手动滚动不暂停朗读；手动切章先暂停再跳转；暂停后往后读再继续，从新位置所在段开头朗读。
- [ ] 杀进程重开：显示暂停态迷你播放器与正确章节/位置，不自动播放；点播放从保存位置所在段开头继续；阅读器打开在同一位置。
- [ ] 单测通过：分段（句末/子句/硬切/emoji 不拆代理对/空段）、定位到段映射、代际令牌忽略过期回调、语速映射、估算器单调性；30 分钟连续听书 + 50 次随机 下一章/上一章/暂停/继续/停止 后队列状态仍一致，无内存持续增长。

### M5 — 加固、可选扩展与真机交付

**范围**：错误文案与空态统一、性能与存储压测、隐私与本地存储审计、无障碍标签、README（安装、免费 Team 重签、已知限制）、Release 归档安装；**选做（不阻塞 v1 发布）**：XPath 引擎启用与 fixture 测试、分页阅读（若第 0 节问题 2 确认首版需要）。

**验收标准**
- [ ] 从干净安装开始，在真机完整走通 P0 全流程脚本：导入并测试书源 → 搜索 → 详情 → 加入书架 → 阅读（改字号/主题）→ 听书（锁屏/耳机/自动下一章/定时）→ 杀进程恢复 → 离线阅读 → 清缓存 → 删除书/书源。
- [ ] 压测：导入 50 个源的批量包在 2 秒内完成校验或给出明确失败；2000 章目录、100 个章节的连续缓存/清理/淘汰循环无崩溃、无状态错乱；缓存占用不超上限；`quick_check` 通过。
- [ ] 错误目录可复现：离线、超时、401/403、429、登录/验证码、空正文、编码异常、无中文音色、音频会话失败、中断、下一章失败、存储不足提示，全部有可操作文案且不崩溃。
- [ ] 隐私审计：抓包/日志确认除书源与封面请求外无外联；无第三方 SDK；日志不出现正文/Cookie/Token；数据库与封面目录不进入 iCloud 备份；导出的书源不含意料之外的字段。
- [ ] 无障碍：核心按钮均有 VoiceOver 标签，UI 在较大 Dynamic Type 下不截断关键操作，正文遵循阅读字号。
- [ ] 交付：Release 配置用所选签名方式（免费 Team 或付费账号）安装到真机成功；复现“到期重签”步骤（免费 Team）并记录数据保留情况；README 完成；v1.0 tag。
- [ ] 若启用 XPath：fixture 用例通过，并在设置/测试报告正确显示引擎状态；若未启用：含 xpath 的书源在测试时返回明确的 `unsupportedEngine`，其余功能不受影响。
- [ ] 已知限制（v1 不支持列表、锁屏进度为估算、暂停后继续可能重复当前句等）写入 README 与“关于”页。

---

## 7. 风险点与应对

| # | 风险 | 触发/表现 | 影响 | 应对与验证 |
|---|---|---|---|---|
| 1 | **iOS ATS 与传输安全** | 书源是 HTTP；证书链旧/TLS 版本低；试图动态加白名单失败 | 请求被系统拦截，书源不可用；全局放开 ATS 降低安全性 | 默认构建只允许 HTTPS：L2 直接拒绝 `http://` 规则，请求被 ATS 拦截时归为 `.atsBlocked` 并提示；确有自有 HTTP 域名时，在 `Info.plist` 为该域名加 `NSExceptionDomains` 并开启 `ALLOW_INSECURE_HTTP_SOURCES` 构建开关重新编译，不开 `NSAllowsArbitraryLoads`；不实现证书信任覆盖。M2 用 HTTP fixture 验证拒绝路径，M5 审计 Info.plist 与构建开关。 |
| 2 | **字符编码** | GBK/GB18030 页面、BOM 与 meta 冲突、HTTP 头 charset 与正文不一致、非法字节、GBK 关键字搜索乱码、emoji 偏移 | 乱码、解析为空、搜索无结果、TTS 读到乱码、位置偏移错位 | `CharsetDecoder` 固定决策链（BOM → HTTP 头 → meta → UTF-8 → GB18030），解码失败用替换字符并统计 U+FFFD 比例，过高则回退重试；关键字用目标字符集编码后再百分号编码；位置统一 UTF-16，硬切按字素簇；fixture 覆盖 UTF-8/GBK/BOM/坏字节/emoji。 |
| 3 | **解析失败与书源漂移** | 站点改 DOM、选择器命中导航/广告、正文为空、Cloudflare/验证码/登录页、JS 渲染页、单章超长 | 搜不到/章节空白/缓存污染；用户误以为 App 坏了 | 解析后做空值与最小有效长度校验，拦截特征命中直接报 `accessRestricted`，不缓存坏内容；测试书源给出分阶段报告；缓存优先保证已有书可读；源规则可随时编辑；绝不内置绕过逻辑。正则限制模式长度与输入大小，优先 CSS；响应 > 5 MB 直接失败，防解析卡死。 |
| 4 | **书源兼容性** | 规则依赖 JS、搜索/目录翻页、Legado 专有语法、JSONPath 过滤器、jQuery 扩展选择器、登录 Cookie | 导入失败或测试失败；用户期望落差 | 在 PRD/Schema/编辑器中写明 v1 子集与限制；Schema 严格拒绝未知字段，校验报错定位到字段；`SourceTester` 让失败原因可见；后续版本按真实需求扩展（先做适配器/翻页，再评估 WebView，且需重新做合规评估）。 |
| 5 | **TTS 后台行为** | 未开 Background Modes/会话未激活导致锁屏后停读；中断结束处理错误；锁屏信息不刷新；章间网络加载被挂起；模拟器行为与真机不同；无中文音色；估算时长漂移 | 锁屏停读、锁屏没有控制、进度错乱、耗电/卡顿 | M4 用真机矩阵验收：Info.plist `audio` + `.playback/.spokenAudio`；`.shouldResume` 才自动恢复，其余保守暂停；章间预取 + `beginBackgroundTask`；会话只在停止时停用；Now Playing 节流更新且倍速折算进时长；无音色明确报错；README 标注模拟器限制。 |
| 6 | **签名与安装** | 免费个人 Team 描述文件 7 天过期后 App 无法启动；设备未信任开发者；Bundle ID 冲突；删 App 导致本地数据丢失；Xcode 升级需重签 | 隔周无法打开；误删丢书架/进度 | 设计不依赖付费能力；M5 用实际签名方式安装并验证锁屏后台；README 写清重签步骤（同 Bundle ID 覆盖安装保留数据、先导出书源）；DB/封面排除 iCloud 备份，换机/删 App 即清空；建议需要长期稳定时选付费账号（1 年）。 |
| 7 | **数据一致性与丢失** | TTS 与阅读同时写位置；TOC 刷新删章；强杀时正在写库；并发缓存/清缓存 | 进度跳回/丢失、外键错乱、缓存状态不一致 | 统一位置单入口 + 单写者协议（暂停并 flush 后再手动导航）；多表写入事务；WAL + busy_timeout；TOC 刷新按 URL upsert 并校正进度；缓存写入/淘汰/清空在同一事务同步 Chapter 状态；不变量与并发测试（M1/M3/M4）。 |
| 8 | **iOS 16 目标与系统 API 限制** | 误用 SwiftData、`@Observable`、新 Navigation/Scroll API；AVFoundation 代理在 Swift 6 严格并发下的隔离报错 | 编译失败或运行时不可用 | 明确部署 16.0；只用 iOS 16 可用 API；状态用 `ObservableObject`；`TTSController` 主 Actor 隔离，回调统一切主线程；升级 Xcode 后先跑真机回归。 |
| 9 | **性能与存储增长** | 超大目录/超长章节一次渲染；缓存无限增长；进度写放大；HTML 解析耗时 | 卡顿、耗电、占满存储、ANR 式无响应 | 第 1.6 节限额；目录与正文虚拟化；重活放后台 actor；进度节流与合并；缓存 LRU 与上限可配；M5 压测（2000 章、100 轮缓存、50 源导入）。 |
| 10 | **合规、隐私与安全** | 用户导入无权访问/付费墙/需登录的源；`headers` 含 Cookie/Token；日志或导出泄露；对外请求被误判为批量抓取 | 法律/条款风险；敏感信息泄露；IP 被封 | 不内置书源；首启与书源页展示合规声明；检测到登录/验证码/付费/403 只提示不绕过；按源限速、单页请求、不做整本下载；DB 文件保护且不进备份；日志与错误摘要脱敏；导出前警告；用户对自己的书源与访问权限负责。 |

---

## 8. 交付物与下一步

- 本文件：`docs/NovelReader-设计方案.md`
- 书源 Schema：`docs/schema/book-source.schema.json`
- 示例书源：`docs/schema/book-source.example.json`

**下一步**：确认第 0 节的 5 个默认假设（尤其是问题 1、2、4、5）。确认后按 M1 开始生成 Xcode 工程与首批代码（先做工程骨架、数据库迁移、书源校验/导入导出与测试），每个里程碑完成即真机安装验收，再进入下一个 M。
