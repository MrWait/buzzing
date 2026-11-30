# Buzzing — 项目概况

## 项目简介

Buzzing 是一个企业级协作平台（类飞书/钉钉/Slack），包含完整的服务端、SDK、客户端代码。

## 技术栈

| 层 | 技术 | 说明 |
|----|------|------|
| 后端 | Rust, loco-rs 0.16 (axum 0.8), sea-orm 1.1 | PostgreSQL |
| SDK | Rust, tokio, reqwest, tokio-tungstenite | 嵌入 Flutter 进程 |
| 客户端 | Flutter 3.9, Riverpod, flutter_rust_bridge 2.11 | 桌面端 (Windows/macOS/Linux) |
| 前端 SPA | Vue 3.5, Pinia 3, Vue Router 4, Axios, Vite 8 | 管理后台/Web 版 |
| 协议 | Protobuf (prost 0.13) | 全平台统一编译 |

## 架构

```
[Flutter Desktop Client]  <--FFI-->  [Rust SDK]  <--WS/HTTP-->  [Rust Backend (loco-rs)]
                                                                       |
[Vue3 SPA (Web)]        <-------------WS/HTTP-------------------> [PostgreSQL]
```

## 模块分布

| 目录 | 说明 |
|------|------|
| `backend/` | Rust 后端 (loco-rs 单体)，按功能拆分子模块 |
| `sdk/` | Rust SDK，通过 FFI 嵌入 Flutter |
| `buzzing/` | Flutter 客户端 |
| `frontend/` | Vue3 SPA 前端 (管理后台/Web版) |
| `proto/` | 共享 Protobuf 定义 |
| `docs/` | 项目文档 |
| `buzzing/sdk_test/` | 基于 dart 的自动化测试框架 |
| `utils` | 使用 js 的数据初始化工具 |
| `backend_test` | 使用 js 的服务端业务测试套件 |

### 后端模块

| 模块 | 路径 | 说明 |
|------|------|------|
| gateway | `backend/gateway/` | API 网关 + WebSocket 信令 |
| im | `backend/im/` | 即时通讯 (聊天/消息/Feed) |
| user | `backend/user/` | 用户 & 部门 & 租户 |
| calendar | `backend/calendar/` | 日历 & 日程 |
| setting | `backend/setting/` | 用户设置 |
| store | `backend/store/` | 文件存储 |
| rtc | `backend/rtc/` | WebRTC 信令 + TURN |
| todo | `backend/todo/` | 任务管理 |
| office | `backend/office/` | 协作文档 (Yjs CRDT) |
| common | `backend/common/` | 共享工具 (ID生成/缓存/配置) |

## 开发规范

- 所有客户端↔服务端通信使用 **Protobuf 编码包 + 命令枚举** 分发
- proto 定义文件存储在 proto/ 目录中。使用 proto v3 版本，无 optional、required
- 后端模块实现 `ExternApp` trait，注册到 `AppHub` 统一分发
- SDK 实现 `AppTrait` / `BizXxx` trait，通过 `invoke` FFI 入口调用
- ID 生成：Snowflake 变体 `[12-bit 集群 | 32-bit 秒级时间戳 | 20-bit 序列]`
- Flutter 状态管理：Riverpod (Notifier + ref.watch)
- 客户端、SDK、服务端均使用 proto 通信，存储在项目目录 proto/ 中
- 客户端实现业务中展示、用户交互的部分，SDK 负责实现业务逻辑（网络接口、服务端交互、数据同步、数据存储、日志、埋点等非 UI 功能）。
- SDK 原则上仅使用 rust 技术栈，如果某个功能无法使用 rust 实现，或者 rust 实现效果比较差，先进行询问。
- 在实现用户请求的功能时，如果功能较为复杂，先给出方案，由用户审核。
- 客户端代码中，style 必须使用 theme.dart 中的定义，不允许硬编码样式。如果 theme.dart 中无适合类型，可自行增加。
- 添加自动化测试用例（包括 buzzing/sdk_test, backend_test），需添加 spec 文件，用于描述用例。且测试用例和 spec 要同步修改。
- backend、SDK 在构建时，自动编译 proto 文件，无需单独生成。
- 服务端可以从 http 请求 token、ws 连接 token 中解析用户的信息。
- 客户端增加文本，使用多语言系统，不要硬编码。
- 前端 SPA 使用 `frontend/` 目录，技术栈 Vue 3.5 + Pinia 3 + Vue Router 4 + Axios + Vite 8。
- 前端 SPA 路由定义在 `frontend/src/router/index.ts`，导航守卫在 `frontend/src/router/guards.ts`。
- 前端 SPA 使用 Pinia store 管理状态，位于 `frontend/src/stores/`。
- 前端 SPA API 请求通过 `frontend/src/services/api.ts`（Axios 实例），自动注入 Bearer token，401 响应触发退出登录。
- 前端 SPA 无需本地化（i18n），文案使用中文硬编码。
- 前端 SPA 样式写在各 SFC 的 `<style scoped>` 中；ProseMirror 编辑器样式在 `frontend/src/styles/editor.css`。
- 前端 SPA 使用 `@/` 别名映射到 `frontend/src/`。
- 前端开发命令：`npm run dev`（开发服务器）、`npm run build`（类型检查+构建）。
- 编写各端代码，添加必要的注释和日志。
- 文件上传下载统一使用 `store` 模块 (`backend/store/`) 的方案：**`object_store` crate (Apache Arrow) + `files` 数据库表**。
  - 存储层：`object_store::LocalFileSystem`，路径前缀通过环境变量 `BUZZING_STORAGE_DIR` 配置（默认 `storage/`）。
  - 元数据层：`files` 表记录上传者、文件名、MIME 类型、大小、MD5、存储 key 等。
  - API：`POST /api/files/upload` 上传，`GET /api/files/{id}` 下载（自动设置正确 Content-Type，图片 inline），`GET /api/files/{id}/info` 查询元数据，`DELETE /api/files/{id}` 软删除。
  - 头像文字图片生成：`common::text_image::text_to_image` 生成 → `store::services::text_image_to_store` 存入 object_store → 写入 `files` 表。
  - 存储 key 格式：`{category}/{yyyy}/{mm}/{snowflake_id}.{ext}`。
  - 存储后端可切换：开发用 `LocalFileSystem`，生产可改为 `AmazonS3` / `GoogleCloudStorage`（仅改初始化代码，业务层无感知）。
- 所有文件上传下载操作都必须通过 store 模块的 API 端点，不允许直接读写文件系统。
- 项目目标是独立部署、结构简单，服务端优先考虑单体结构，且 DB 尽量只使用 PG。
- 修改代码后无需自行编译验证，如果有编译报错，用户会显式提出问题。
- SDK、服务端业务逻辑中，需要添加足够日志，在请求出入口、关键处理节点、状态变更中。
- **锁规范（服务端）**：tokio::sync 的 Mutex/RwLock 不可重入且无死锁检测。
  - 禁止在持有某把锁时，调用会对**同一把锁**再次加锁的函数（如 `push_chat_update` 内部会对 chat 缓存重取读锁）。
  - 需要在持锁块内变更缓存状态、块外再调推送类函数时，先在锁内取出所需数据（如 `user_ids`、`version`），释放锁后再调用。
  - 读锁内可再取读锁（reader 可重入）；写锁内取读锁/写锁均会自死锁。

## MCP / Flutter Driver（本地 Agent 测试）

项目根目录的 `opencode.jsonc` 已接入官方 Dart/Flutter MCP server，优先用它做 Flutter 侧的
分析、测试和 UI 冒烟，而不是反复手写 `flutter test` / 截图命令。

### 配置与验证

- 配置位置：`opencode.jsonc` → `mcp.servers.dart`
- 已启用 category：`cli`（`run_tests` / `dart_fix` / `dart_format`）、`flutter_app_lifecycle`
- 验证：`opencode mcp list` 应显示 `dart connected`
- 查看版本：`dart mcp-server --version`

### 使用约定

- Flutter 改动后优先调用：
  - `tools.dart.run_tests`（root 指向 `buzzing/buzzing`）
  - `tools.dart.analyze_files`
  - `dart format` / `dart_fix` 按需
- 运行中 app 的检查流程：
  1. `dtd` → `listDtdUris`
  2. `dtd` → `connect`（选择 workspace 匹配的 URI）
  3. `dtd` → `listConnectedApps`
  4. 使用 `get_runtime_errors` / `widget_inspector` / `hot_reload` / `flutter_driver_command`
- 启动带 Driver 的客户端：
  ```bash
  flutter run -d macos --dart-define=ENABLE_FLUTTER_DRIVER=true
  ```
- 新增可交互控件时，必须加稳定的 `ValueKey` 或 `Semantics`。
  - AI 页面已有：`nav_ai`、`ai_new_task`、`ai_search_toggle`、`ai_sidebar_*`、
    `ai_group_add_*`、`ai_group_menu_*`、`ai_session_*`、`ai_template_*`、
    `ai_new_task_input/send`、`ai_chat_input/send/stop`、`ai_inspector_toggle`、`ai_retry`

### Flutter Driver 限制

- 只支持 finder，不支持像素坐标点击
- `ChoiceChip` 等控件用 `ByValueKey` 点击可能超时，改用 `ByText`
- `enter_text` 前先 `tap` 输入框；多个输入框必须用 key 或 semantics 区分
- 有持续动画时先 `set_frame_sync=false`
- hover、右键、拖拽面板、焦点顺序仍主要依赖 widget test / 人工检查

### 边界

- MCP 是本地 Agent 工具，不进入 CI；CI 仍使用 `flutter test` / `cargo test`
- release 禁止启用 `ENABLE_FLUTTER_DRIVER`
- 若 MCP 启动的客户端出现 `command not support` 或枚举缺失，先重建 Rust：
  `cd buzzing/rust && cargo build --release`，再重新 `flutter build/run`

## 文档导航

| 文档 | 描述 |
|------|------|
| [架构概览](docs/architecture.md) | 整体架构、技术栈、分层设计 |
| [服务端](docs/server/) | 后端模块划分、路由、数据库、关键设计 |
| [SDK](docs/sdk/) | Rust SDK 模块划分、FFI 桥接、网络层 |
| [客户端](docs/flutter/) | Flutter 客户端页面、状态管理、路由、设计指南、主题系统 |
| [协议与 API](docs/protocol.md) | Protobuf 协议、命令枚举、数据流 |
| [数据库](docs/database.md) | 数据库表结构、关系说明 |
| [数据同步](docs/data_sync.md) | 离线同步底座：Feed 快速通道 / 消息按需通道 / Pipeline 实体变更通道；含 Web 端内存版实现约定 |
| [日历业务](docs/calendar/calendar_p1.md) | 日历业务功能 PRD (Phase 1)、日程排列算法 |
| [服务端测试](docs/backend_test.md) | 服务端测试套件 |
| [前端（frontend）](docs/frontend/) | Vue3 SPA 架构、路由、Layout、状态管理、协同编辑、设计指南 |
| [office 业务](docs/office/)| office 业务相关文档，包括 roadmap，PRD，设计方案等|
| [视频会议业务](docs/vc/)| vc 业务相关文档，包括 milestone，PRD，设计方案等 |
| [IM 业务](docs/im/) | IM 业务相关文档，包括 milestone，PRD，设计方案等 |
| [openapp 业务](docs/openapp/) | openapp 业务相关文档，包括 milestone，PRD，设计方案等 |
| [AI Work 业务](docs/ai/) | AI Work（对话助手 / 任务日程智能 / Coding）PRD 与后续设计 |

## 编译命令
常用命令已迁移到 xmake，且支持 x alias，大部分命令都可以通过 xmake 运行。如果新增命令或脚本，建议添加到 xmake.lua。

### protoc（vendored，勿装/勿升级系统 protobuf）
代码生成与 Rust 构建统一使用仓库内固定版本的 protoc（`tool/protoc/protoc.sh`，当前 36.2），
不使用也不修改本机 brew/apt/choco 安装的 protobuf —— 系统 protobuf 被其它项目升级后极易与本项目 ABI 错位。

- 首次拉取代码后执行一次：`just protoc_ensure`（下载到 `tool/protoc/cache/`，不入库）
- 查看状态与路径：`just protoc_status`
- 当前 shell 临时使用：`eval "$(tool/protoc/protoc.sh env)"`
- 升级版本：改脚本内 `PROTOC_VERSION` 与五个平台的 sha256，然后 `just protoc_ensure`

注入点已覆盖：`flutter build`（cargokit 三端入口）、`proto/pb.py`、`buzzing/util.py`、
`buzzing/sdk_test/*`、`sdk/.cargo/config.toml`、`backend/.cargo/config.toml`。
