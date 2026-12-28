# NovelReader

仅个人自用的 iOS 小说阅读 App：**iOS 16+**、SwiftUI + GRDB（本地 SQLite）、无账号、无后端、无云同步、不上架。

- 设计方案：[`docs/NovelReader-设计方案.md`](docs/NovelReader-设计方案.md)
- 书源格式：Schema [`docs/schema/book-source.schema.json`](docs/schema/book-source.schema.json) · 示例 [`docs/schema/book-source.example.json`](docs/schema/book-source.example.json)
- M1 交付说明：[`docs/M1-交付说明.md`](docs/M1-交付说明.md) · M1 验收记录：[`docs/M1-验收记录.md`](docs/M1-验收记录.md)
- M2 验收记录：[`docs/M2-验收记录.md`](docs/M2-验收记录.md) · M3 验收记录：[`docs/M3-验收记录.md`](docs/M3-验收记录.md) · M4 验收记录：[`docs/M4-验收记录.md`](docs/M4-验收记录.md)

> 本项目没有 Mac 也能开发与出包：**一切以 GitHub Actions 的 macOS runner 结果为准**（`.github/workflows/ci.yml`）。

## 目录结构

```
.
├── Configs/                         # Shared.xcconfig / Local.example.xcconfig（Local.xcconfig 不入库）
├── NovelReader/                     # App target（SwiftUI，iOS 16+）
│   ├── App/                         # NovelReaderApp / AppEnvironment / RootView
│   ├── Features/                    # Bookshelf / Search / Sources / Settings …
│   ├── Playback/                    # 听书（M4）
│   ├── Shared/                      # Theme / Components
│   └── Resources/                   # Info.plist / Assets.xcassets
├── Packages/NovelKit/               # 纯逻辑 Swift Package（不依赖 SwiftUI / AVFoundation）
│   ├── Sources/NovelKit/
│   │   ├── Domain/                  # 模型、AppError、ReadingLocator、Paragraphs
│   │   ├── Persistence/             # AppDatabase、Migrations、Repositories
│   │   ├── SourceEngine/            # SourceValidator / SourceNormalizer / SourceArchive / JSONValue（M2 起加 HTTP、提取器）
│   │   ├── Chapter/                 # ChapterContentService、CacheService（M2/M3）
│   │   ├── SpeechCore/              # 分段、队列、语速（M4）
│   │   └── Support/                 # AppPaths
│   └── Tests/NovelKitTests/         # 单元测试 + Fixtures
├── docs/                            # 设计方案、交付说明、验收记录、schema
├── tools/                           # 运维脚本（GitHub API 推送 / CI 日志、App 图标生成）
├── project.yml                      # XcodeGen 工程描述（生成 NovelReader.xcodeproj，不入库）
└── .github/workflows/ci.yml         # CI：swift test + XcodeGen + iOS 模拟器构建
```

## CI 做什么

`.github/workflows/ci.yml` 只有一个 `verify` job（`macos-15-intel`），顺序执行：

1. `cd Packages/NovelKit && swift package resolve && swift test`（全部单元测试，依赖版本由 `Package.resolved` 锁定）
2. `brew install xcodegen && xcodegen generate`（由 `project.yml` 生成 `NovelReader.xcodeproj`）
3. `xcodebuild -project NovelReader.xcodeproj -scheme NovelReader -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build`
4. `xcodebuild ... -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/DerivedDataDevice CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build`，把 `Release-iphoneos/NovelReader.app` 放进 `Payload/` 并 `zip` 成 `build/NovelReader-unsigned.ipa`

产物：`ci-artifacts-<run>`（`build/xcodebuild.log`、生成的 `project.pbxproj`、`Package.resolved`，保留 14 天）与 `unsigned-ipa`（`NovelReader-unsigned.ipa` + `xcodebuild-device.log`，保留 30 天）。未签名 `.ipa` 用 Windows 侧载工具（Sideloadly / AltStore）以免费 Apple ID 重签后即可安装，步骤见 `docs/M5-侧载与重签指南.md`。

> 为什么合并成单个 job：macOS runner 容量紧张，拆成两个 job 时曾出现其中一个排队 15 分钟未分到 runner 被取消；单 job 只排一次队。
> 为什么是 `macos-15-intel`：首次用 `macos-15`（arm64）排队 15 分钟未分到 runner 被取消。

## 在 Mac 上本地构建（可选）

```bash
brew install xcodegen
xcodegen generate            # 生成 NovelReader.xcodeproj（由 project.yml 派生的生成物，不入库）
open NovelReader.xcodeproj   # 或直接命令行：
# 单元测试
cd Packages/NovelKit && swift test
# 模拟器构建
xcodebuild -project NovelReader.xcodeproj -scheme NovelReader -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

增删源文件后重新执行 `xcodegen generate`（`project.yml` 用目录扫描，不需要手工维护文件列表）。

## 真机签名（摘要）

- 复制 `Configs/Local.example.xcconfig` 为 `Configs/Local.xcconfig`（已被 `.gitignore` 忽略，不要提交），填写：
  - `NOVELREADER_DEVELOPMENT_TEAM`：Apple ID 对应的 Team ID（免费个人 Team 也有，10 位）
  - `NOVELREADER_BUNDLE_ID`：真机安装用的唯一 Bundle ID
- 免费个人 Team 的签名 7 天过期：到期后同 Bundle ID 重新签名覆盖安装可保留本地数据；**删除 App 会清空本地数据**（先导出书源）。
- 不用 Mac 的 Windows 侧载（Sideloadly / AltStore 等）与到期重签步骤、以及未签名 `.ipa` 的下载方式，见 `docs/M5-侧载与重签指南.md`（CI 已产出 `unsigned-ipa` artifact，支持 Windows 侧载）。

## 书源与合规

- **不内置任何书源**，也不提供书源下载；书源由用户自行导入（新建 / 粘贴 JSON / 从文件导入 / 编辑器），仅用于解析**有权访问的公开内容**。
- **阅读（Legado）书源备份适配（M6 增量）**：粘贴或文件导入时自动识别单个 Legado 书源、书源数组或 `{"sources":[…]}` 包装，把能用 v1 子集表达的书源转换为 v1 书源后走原有校验 / 预览 / 冲突 / 导入流程；依赖 JavaScript、XPath、POST、登录态（Cookie / Authorization）、验证码等能力的书源会被跳过并在预览页列出原因。只做本地格式转换，不联网、不扩大引擎能力，详见 `docs/M6-Legado导入适配.md`。
- **不绕过**付费墙、DRM、登录、验证码或任何反爬机制；遇到访问受限只提示原因。
- 听书只使用**系统语音**（不联网 TTS）；不集成第三方分析 / 广告 SDK。
- 书源校验：L1 结构（对齐 Schema，未知字段直接拒绝）+ L2 语义（引擎/选项匹配、flags 去重、正则须可编译、请求头黑名单、URL 模板变量白名单、默认严格 HTTPS）。所有错误带 RFC 6901 JSON Pointer。
- 联网范围（M2 起）：只有书源引擎（`RequestScheduler → HTTPClient → BookSourceEngine`）会按你导入的书源规则请求公开页面；`URLSession` 为 ephemeral 配置，不保存 Cookie / 缓存、不维护登录态；响应体上限 5 MB；单源限速、全局并发 ≤ 3；超时 / 5xx 有上限地重试，401/403/404/429 与解析失败不重试。
- 听书（M4）：只使用系统 `AVSpeechSynthesizer` 中文音色，不联网、不导出或合成音频文件；`Info.plist` 仅声明 `UIBackgroundModes = ["audio"]`。

## 进度

| 阶段 | 内容 | 状态 | CI 证据 |
|---|---|---|---|
| M1 批次 1–4 | 数据层、仓储、进度单入口、书源校验/规范化/导入导出（78 个单元测试） | ✅ | run #3（78 tests, 0 failures） |
| M1 批次 5 | App target 骨架、XcodeGen 工程、CI 增加 iOS 模拟器构建 | ✅ | run #4（tests + BUILD SUCCEEDED） |
| M1 批次 6 | 书源管理 UI（列表/启停/删除/导入预览/粘贴与文件导入/导出/编辑器） | ✅ | run #5（iOS BUILD SUCCEEDED） |
| M1 批次 7 | README、验收记录、CI 单 job 合并 | ✅ | run #6（78 tests + iOS BUILD SUCCEEDED） |
| M2 | 书源引擎（HTTPClient / RequestScheduler / CSS·Regex·JSONPath 提取器 / 内容清洗 / 编码 / URL 模板）、搜索、详情与目录、测试报告、搜索 / 详情 UI | ✅ 代码 + 单测；真机项待验 | 见 `docs/M2-验收记录.md`（run #7–#19） |
| M3 | 书架 / 目录刷新、阅读器（垂直滚动、排版、主题、位置恢复）、缓存服务与 LRU、章节内容服务（缓存优先 / single-flight / 预取）、历史与缓存管理 UI | ✅ 代码 + 单测；真机项待验 | 见 `docs/M3-验收记录.md`（run #11–#19） |
| M4 | 系统 TTS 听书：分段 / 队列 / 定位映射 / 语速映射与估算（NovelKit SpeechCore，50 个单测）；TTSController 状态机、音色、后台音频、锁屏 / 控制中心 / 远程命令、中断与路由、定时、迷你与全屏播放器、阅读器跟随高亮 | ✅ 代码 + 单测；真机项待验 | 见 `docs/M4-验收记录.md`（run #14–#19；#14/#15 排队取消，#16 起实际执行，#19 全绿） |
| M5 | 加固与真机交付：CI 产出未签名 `.ipa`（`unsigned-ipa` artifact）、隐私清单 `PrivacyInfo.xcprivacy`、压测单测 `StressTests`（50 源批量校验 / 2000 章目录 / 100 轮缓存清理淘汰 / 50 次快速切章）、Windows 侧载与 7 天重签指南、真机验收脚本 | ✅ 自动项全部完成；可选扩展（XPath / 分页）未做；真机项待验 | 见 `docs/M5-验收记录.md` 与 `docs/M5-侧载与重签指南.md`（run #19 全绿） |
| M6 增量 | 阅读（Legado）书源备份导入适配：`LegadoSourceAdapter` + 预览页跳过列表；`LegadoSourceAdapterTests` 9 个用例 | ✅ 代码 + 单测；真机项待验 | 见 `docs/M6-Legado导入适配.md` |

**最近一次全绿（run #19，提交 `2e552860ea`）**：`swift test` **265 个测试 0 失败**（M1 78 + M2 86 + M3 27 + M4 SpeechCore 50 + M5 压测 4）；iOS 模拟器 `BUILD SUCCEEDED`；Release `iphoneos` 未签名构建 `DEVICE BUILD SUCCEEDED`，`NovelReader-unsigned.ipa` 5,066,659 字节（arm64，`com.nandeyou.novelreader` 0.1.0，含 `UIBackgroundModes = [audio]` 与 `PrivacyInfo.xcprivacy`）。真机安装与验收按 `docs/M5-侧载与重签指南.md` 和 `docs/M5-验收记录.md` 逐项勾选。

CI 运行记录：<https://github.com/nandeyou/potential-lamp/actions>

## 已知限制（v1）

- 书源为自研 v1 子集，严格拒绝未知字段；**不接受 Legado 原生格式直接入库**，只能经 M6 的 `LegadoSourceAdapter` 适配为 v1 子集后导入，依赖 JS / XPath / POST / 登录态的 Legado 书源会被跳过。
- 默认只允许 HTTPS 书源（`http://` 在 L2 校验即被拒绝）；确需自有 HTTP 域名时要按设计方案 7.1 为单个域名加 ATS 例外并开启构建开关。
- v1 仅垂直滚动阅读；XPath 为可选引擎（M2 起标记为 `unsupportedEngine`，不启用时不影响其它功能）。
- 锁屏 / 播放器里的进度与时长是**估算值**（系统 TTS 不提供真实时长与精确 seek）；暂停后继续可能重复当前句；锁屏进度条不可拖动。
- 定时停止按壁钟计时，App 被杀后计时不恢复；听书会话在杀进程重开后只恢复为“暂停态迷你播放器”，不会自动播放。
- 模拟器上的系统语音音色 / 中断 / 耳机行为与真机不同，验收以真机为准。
- 同一时间只支持本地单设备使用，不做同步与多端。
