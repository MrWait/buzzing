# app-ai / M0 ACP spike

M0 阶段的最小 ACP v1 客户端与场景探针，仅用于验证 opencode 运行时能力，不是最终 SDK 抽象。

## 运行

```bash
cd sdk
cargo run -p app-ai --bin m0-spike
```

官方 ACP SDK spike（M1-05）：

```bash
cargo run -p app-ai --bin acp-sdk-spike -- --bin /path/to/opencode --home /tmp/ai-sdk-spike
cargo run -p app-ai --bin acp-sdk-spike -- --edit --cwd /tmp/fixture
```

默认运行全部场景；指定场景：

```bash
cargo run -p app-ai --bin m0-spike -- --scenario chat --scenario permission
```

常用参数：

```bash
--bin /path/to/opencode      # 默认取 OPENCODE_BIN 或 PATH 中的 opencode
--home /path/to/isolated     # 默认 target/ai-spike/m0-<timestamp>
--model opencode/deepseek-v4.1-flash-free
--verbose                    # 把 opencode stderr 打到终端
```

## 场景

`chat` / `permission` / `permission_modes` / `skill` / `terminal` / `load` / `session` / `mode` / `cancel` / `model`

报告写入：

- `<home>/m0-report.json`
- `target/ai-spike/m0-report.json`（最新一次）

## 说明

- 使用独立 `XDG_*` / `OPENCODE_DB`，不连接用户已运行的 opencode service。
- 默认使用 `opencode/*-free` 模型，不需要账号；BYOK keychain 已接入 `keyring`（provider config/env 注入待做）。
- 客户端 capability 中 `fs=false`、`terminal=false`；opencode 自己执行 shell，工具输出通过 `tool_call` 上报。
- 仅验证 macOS arm64；三端打包、签名、公证与版本分发在 M0/M1 继续。
