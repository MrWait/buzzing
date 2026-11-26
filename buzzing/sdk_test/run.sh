#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# 注入仓库内 vendored protoc（PATH + PROTOC），供 prost-build 使用。
# 见 tool/protoc/protoc.sh help
PROTOC_TOOL="$(cd "$SCRIPT_DIR/../.." && pwd)/tool/protoc/protoc.sh"
if [ -f "$PROTOC_TOOL" ]; then
  eval "$(sh "$PROTOC_TOOL" env)"
fi

echo "=== Regenerating SDK test proto (idl)..."
"$SCRIPT_DIR/gen_proto.sh"

echo "=== Building Rust librust_lib_buzzing.dylib (release)..."
(cd "$SCRIPT_DIR/../rust" && cargo build --release)

echo ""
echo "=== Running SDK tests..."
cd "$SCRIPT_DIR"
dart test --concurrency=1 --reporter expanded "$@"
