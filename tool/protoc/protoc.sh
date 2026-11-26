#!/bin/sh
# =============================================================================
# buzzing vendored protoc 管理器
#
# 目的：项目依赖固定版本的 protoc，但不安装 / 不升级到系统（brew、apt、choco），
#       避免因为某个项目升级 protobuf 把别的项目编译搞挂。
#       二进制按需下载到 tool/protoc/cache/，不进 git。
#
# 子命令：
#   ensure            确保 protoc 就绪（缺失则下载 + 校验），打印其路径
#   which             同 ensure，只输出路径，便于 $(...)
#   env               输出可 eval 的环境变量（PATH / PROTOC）
#   run <args...>     用 vendored protoc 执行
#   status            显示当前配置与缓存状态
#   clean             删除已下载的缓存与 bin 软链
#
# 环境变量：
#   BUZZING_PROTOC_VERSION              覆盖 pin 的版本（默认 36.2）
#   BUZZING_PROTOC_CACHE                覆盖缓存目录（默认 tool/protoc/cache）
#   BUZZING_PROTOC_BASE_URL             覆盖下载源（默认 GitHub Releases 前缀）
#   BUZZING_PROTOC_OFFLINE=1            禁止联网，只用已有缓存
#   BUZZING_PROTOC_NO_VERIFY=1          跳过 sha256 校验（不推荐）
#   BUZZING_PROTOC_NO_AUTO_DOWNLOAD=1   让 `env` 不触发下载
#
# 用法示例：
#   eval "$(tool/protoc/protoc.sh env)"     # 当前 shell 内生效
#   tool/protoc/protoc.sh run --version
# =============================================================================

set -eu

PROTOC_VERSION="${BUZZING_PROTOC_VERSION:-36.2}"
BASE_URL="${BUZZING_PROTOC_BASE_URL:-https://github.com/protocolbuffers/protobuf/releases/download}"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CACHE_ROOT="${BUZZING_PROTOC_CACHE:-$SCRIPT_DIR/cache}"
BIN_DIR="$SCRIPT_DIR/bin"

log() { printf '%s\n' "$*" >&2; }
die() {
  log "protoc: 错误: $*"
  exit 1
}

# --- 平台 -> 官方 release 资产名 ------------------------------------------------
detect_asset() {
  _os=$(uname -s 2>/dev/null || echo unknown)
  _arch=$(uname -m 2>/dev/null || echo unknown)
  case "$_os" in
    Darwin)
      case "$_arch" in
        arm64 | aarch64) echo osx-aarch_64 ;;
        x86_64 | amd64) echo osx-x86_64 ;;
        *) die "不支持的 macOS 架构: $_arch" ;;
      esac
      ;;
    Linux)
      case "$_arch" in
        aarch64 | arm64) echo linux-aarch_64 ;;
        x86_64 | amd64) echo linux-x86_64 ;;
        *) die "不支持的 Linux 架构: $_arch" ;;
      esac
      ;;
    MINGW* | MSYS* | CYGWIN* | Windows_NT) echo win64 ;;
    *) die "不支持的系统: $_os" ;;
  esac
}

exe_suffix_for() {
  case "$1" in
    win64) echo '.exe' ;;
    *) echo '' ;;
  esac
}

# --- 固定版本的官方 sha256（换版本时必须同步更新） ------------------------------
sha256_for() {
  case "$1" in
    osx-aarch_64) echo '9cd98a532c5c5e0c4161314de0225de27e4c8a323917b6ea7b1b714d3ae23466' ;;
    osx-x86_64) echo '228cc7add4616cc14ca5e80dee83209d44449a7aee95a914ae748fa374efb078' ;;
    linux-x86_64) echo '121f6c7afe1d4d0e3ea6aab9432038599250134cbf4474cb1167d2c7decd4278' ;;
    linux-aarch_64) echo '8b8f18bd2b30346efbc698dd5a73dd7c805f3ef8380f6dfc95c768f3f1852f6a' ;;
    win64) echo 'f0c128dc0d8492eceece83bb459a4c0e316764b929ffbf1aa416357fd644edd3' ;;
    *) echo '' ;;
  esac
}

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  else
    echo ''
  fi
}

download() {
  _url=$1
  _out=$2
  if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$_out" "$_url"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$_out" "$_url"
  else
    die '需要 curl 或 wget 来下载 protoc'
  fi
}

extract_zip() {
  _src=$1
  _dst=$2
  mkdir -p "$_dst"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q -o "$_src" -d "$_dst"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$_src" "$_dst"
  else
    die '需要 unzip 或 python3 来解压 protoc'
  fi
}

# cache 中的真实二进制路径
cache_bin_path() {
  echo "$CACHE_ROOT/$PROTOC_VERSION/$ASSET/bin/protoc$EXE"
}

# 稳定入口（软链 / 复制到 bin/），供 PATH 与 PROTOC 使用
publish_bin() {
  _real=$1
  mkdir -p "$BIN_DIR"
  if [ "$EXE" = '.exe' ]; then
    # Windows 上软链对 cargo / CMake 不可靠，直接复制
    cp -f "$_real" "$BIN_DIR/protoc.exe"
  else
    ln -sfn "$_real" "$BIN_DIR/protoc" 2>/dev/null || cp -f "$_real" "$BIN_DIR/protoc"
    chmod +x "$BIN_DIR/protoc" 2>/dev/null || true
  fi
}

version_ok() {
  _out=$("$1" --version 2>/dev/null || true)
  case "$_out" in
    *"$PROTOC_VERSION"*) return 0 ;;
    *) return 1 ;;
  esac
}

ensure() {
  ASSET=$(detect_asset)
  EXE=$(exe_suffix_for "$ASSET")
  _bin=$(cache_bin_path)

  if [ -x "$_bin" ] && version_ok "$_bin"; then
    publish_bin "$_bin"
    printf '%s\n' "$_bin"
    return 0
  fi

  if [ "${BUZZING_PROTOC_OFFLINE:-0}" = '1' ]; then
    die "protoc $PROTOC_VERSION 尚未缓存，且 BUZZING_PROTOC_OFFLINE=1 禁止联网。可手动放到: $_bin"
  fi

  _url="$BASE_URL/v$PROTOC_VERSION/protoc-$PROTOC_VERSION-$ASSET.zip"
  log "protoc: 首次使用，正在下载 $PROTOC_VERSION ($ASSET)..."
  log "protoc:   $_url"

  mkdir -p "$CACHE_ROOT"
  _tmp_zip="$CACHE_ROOT/.download.$$.zip"
  _tmp_dir="$CACHE_ROOT/.extract.$$"
  trap 'rm -f "$_tmp_zip"; rm -rf "$_tmp_dir"' EXIT HUP INT TERM

  download "$_url" "$_tmp_zip" || die "下载失败：$_url（可设置 BUZZING_PROTOC_BASE_URL 指向镜像）"

  _expect=$(sha256_for "$ASSET")
  if [ "${BUZZING_PROTOC_NO_VERIFY:-0}" != '1' ]; then
    _actual=$(file_sha256 "$_tmp_zip")
    if [ -z "$_actual" ]; then
      log 'protoc: 警告: 找不到 sha256 工具，跳过校验'
    elif [ -z "$_expect" ]; then
      log "protoc: 警告: 没有 $ASSET 的内置 sha256，跳过校验"
    elif [ "$_actual" != "$_expect" ]; then
      die "sha256 不匹配（期望 $_expect，实际 $_actual），已中止"
    fi
  fi

  rm -rf "$_tmp_dir"
  extract_zip "$_tmp_zip" "$_tmp_dir"

  if [ ! -f "$_tmp_dir/bin/protoc$EXE" ]; then
    die '压缩包结构与预期不符（缺少 bin/protoc）'
  fi
  chmod +x "$_tmp_dir/bin/protoc$EXE" 2>/dev/null || true
  # macOS 上从网络来的二进制偶尔带 quarantine 标记
  if [ "$(uname -s)" = 'Darwin' ] && command -v xattr >/dev/null 2>&1; then
    xattr -c "$_tmp_dir/bin/protoc$EXE" 2>/dev/null || true
  fi

  if ! version_ok "$_tmp_dir/bin/protoc$EXE"; then
    die "下载的二进制无法运行或版本不符（期望 $PROTOC_VERSION）：$_tmp_dir/bin/protoc$EXE"
  fi

  _target_dir="$CACHE_ROOT/$PROTOC_VERSION/$ASSET"
  rm -rf "$_target_dir"
  mkdir -p "$(dirname "$_target_dir")"
  mv "$_tmp_dir" "$_target_dir"

  rm -f "$_tmp_zip"
  trap - EXIT HUP INT TERM

  publish_bin "$_target_dir/bin/protoc$EXE"
  log "protoc: 就绪 -> $_target_dir/bin/protoc$EXE"
  printf '%s\n' "$_target_dir/bin/protoc$EXE"
}

cmd_env() {
  ASSET=$(detect_asset)
  EXE=$(exe_suffix_for "$ASSET")

  _auto=1
  for _a in "$@"; do
    case "$_a" in
      --no-download | offline) _auto=0 ;;
    esac
  done

  _bin=''
  if [ "$_auto" = '1' ] && [ "${BUZZING_PROTOC_NO_AUTO_DOWNLOAD:-0}" != '1' ]; then
    _bin=$(ensure) || _bin=''
  else
    _cached=$(cache_bin_path)
    if [ -x "$_cached" ]; then _bin=$_cached; fi
  fi

  if [ -z "$_bin" ]; then
    log "protoc: 警告: vendored protoc 不可用，将回退到系统 PATH 中的 protoc"
    log "protoc:   执行 tool/protoc/protoc.sh ensure 以准备本地版本"
    return 0
  fi

  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *) printf 'export PATH="%s:%s"\n' "$BIN_DIR" "$PATH" ;;
  esac
  printf 'export PROTOC="%s"\n' "$BIN_DIR/protoc$EXE"
}

cmd_status() {
  ASSET=$(detect_asset)
  EXE=$(exe_suffix_for "$ASSET")
  _bin=$(cache_bin_path)

  printf 'version   : %s\n' "$PROTOC_VERSION"
  printf 'platform  : %s\n' "$ASSET"
  printf 'cache     : %s\n' "$CACHE_ROOT"
  printf 'expected  : %s\n' "$_bin"
  if [ -x "$_bin" ]; then
    printf 'state     : ready (%s)\n' "$("$_bin" --version 2>/dev/null || echo '无法执行')"
  else
    printf 'state     : missing（运行 ensure 下载）\n'
  fi
  if [ -e "$BIN_DIR/protoc$EXE" ]; then
    printf 'launcher  : %s\n' "$BIN_DIR/protoc$EXE"
  fi
  printf 'system    : %s\n' "$(command -v protoc 2>/dev/null || echo '无')"
}

usage() {
  cat <<'EOF'
buzzing vendored protoc 管理器

子命令：
  ensure            确保 protoc 就绪（缺失则下载 + 校验），打印其路径
  which             同 ensure，只输出路径，便于 $(...)
  env               输出可 eval 的环境变量（PATH / PROTOC）
  run <args...>     用 vendored protoc 执行
  status            显示当前配置与缓存状态
  clean             删除已下载的缓存与 bin 软链

环境变量：
  BUZZING_PROTOC_VERSION              覆盖 pin 的版本
  BUZZING_PROTOC_CACHE                覆盖缓存目录
  BUZZING_PROTOC_BASE_URL             覆盖下载源前缀
  BUZZING_PROTOC_OFFLINE=1            禁止联网，只用已有缓存
  BUZZING_PROTOC_NO_VERIFY=1          跳过 sha256 校验（不推荐）
  BUZZING_PROTOC_NO_AUTO_DOWNLOAD=1   让 env 不触发下载

用法示例：
  eval "$(tool/protoc/protoc.sh env)"     # 当前 shell 内生效
  tool/protoc/protoc.sh run --version
EOF
}

CMD="${1:-help}"
[ $# -gt 0 ] && shift

case "$CMD" in
  ensure) ensure ;;
  which | path) ensure ;;
  env) cmd_env "$@" ;;
  status) cmd_status ;;
  run)
    _bin=$(ensure)
    exec "$_bin" "$@"
    ;;
  clean)
    rm -rf "$CACHE_ROOT"
    rm -rf "$BIN_DIR"
    log 'protoc: 缓存已清除'
    ;;
  help | -h | --help) usage ;;
  *)
    log "protoc: 未知子命令 '$CMD'"
    usage
    exit 1
    ;;
esac
