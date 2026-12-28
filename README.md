# NovelReader

仅个人自用的 iOS 小说阅读 App：**iOS 16+**、SwiftUI + GRDB（本地 SQLite）、无账号、无后端、无云同步、不上架。

- 设计方案：[`docs/NovelReader-设计方案.md`](docs/NovelReader-设计方案.md)
- 书源格式：Schema [`docs/schema/book-source.schema.json`](docs/schema/book-source.schema.json) · 示例 [`docs/schema/book-source.example.json`](docs/schema/book-source.example.json)
- M1 交付说明：[`docs/M1-交付说明.md`](docs/M1-交付说明.md) · M1 验收记录：[`docs/M1-验收记录.md`](docs/M1-验收记录.md)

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

产物：`build/xcodebuild.log`、生成的 `project.pbxproj`、`Package.resolved` 作为 artifact 上传（保留 14 天）。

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
- 不用 Mac 的 Windows 侧载（AltStore / Sideloadly 等）与到期重签步骤，以及未签名 `.ipa` 的产出方式，在 M5 的交付文档中给出。

## 书源与合规

- **不内置任何书源**，也不提供书源下载；书源由用户自行导入（新建 / 粘贴 JSON / 从文件导入 / 编辑器），仅用于解析**有权访问的公开内容**。
- **不绕过**付费墙、DRM、登录、验证码或任何反爬机制；遇到访问受限只提示原因。
- 听书只使用**系统语音**（不联网 TTS）；不集成第三方分析 / 广告 SDK。
- 书源校验：L1 结构（对齐 Schema，未知字段直接拒绝）+ L2 语义（引擎/选项匹配、flags 去重、正则须可编译、请求头黑名单、URL 模板变量白名单、默认严格 HTTPS）。所有错误带 RFC 6901 JSON Pointer。
- M1 阶段 App **不发起任何网络请求**（不创建 `URLSession`）。

## 进度

| 阶段 | 内容 | 状态 | CI 证据 |
|---|---|---|---|
| M1 批次 1–4 | 数据层、仓储、进度单入口、书源校验/规范化/导入导出（78 个单元测试） | ✅ | run #3（78 tests, 0 failures） |
| M1 批次 5 | App target 骨架、XcodeGen 工程、CI 增加 iOS 模拟器构建 | ✅ | run #4（tests + BUILD SUCCEEDED） |
| M1 批次 6 | 书源管理 UI（列表/启停/删除/导入预览/粘贴与文件导入/导出/编辑器） | ✅ | run #5（iOS BUILD SUCCEEDED） |
| M1 批次 7 | README、验收记录、CI 单 job 合并 | ✅ | run #6（见 Actions 记录；之后以最新一次运行为准） |
| M2–M5 | 书源引擎与搜索、阅读器与缓存、系统 TTS 听书、加固与真机交付 | ⏳ | — |

CI 运行记录：<https://github.com/nandeyou/potential-lamp/actions>

## 已知限制（v1）

- 书源为自研 v1 子集，**不兼容** Legado 等第三方规则格式；严格拒绝未知字段。
- 默认只允许 HTTPS 书源（`http://` 在 L2 校验即被拒绝）；确需自有 HTTP 域名时要按设计方案 7.1 为单个域名加 ATS 例外并开启构建开关。
- v1 仅垂直滚动阅读；XPath 为可选引擎（M2 起标记为 `unsupportedEngine`，不启用时不影响其它功能）。
- 锁屏进度条为估算值（系统 Now Playing 限制）；暂停后继续可能重复朗读当前句。
- 同一时间只支持本地单设备使用，不做同步与多端。
