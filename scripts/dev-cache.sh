#!/usr/bin/env bash
# 只管理当前工作区自己的开发和测试产物。--trim 由开发者在构建空闲时调用。
set -euo pipefail
cd "$(dirname "$0")/../src-tauri"
target_dir="$PWD/target"
debug_dir="$target_dir/debug"
limit_kib=$((8 * 1024 * 1024))

if [[ $# -gt 1 || ( $# -eq 1 && $1 != --trim ) ]]; then
  echo "用法：pnpm cache:dev [--trim]" >&2
  exit 2
fi
if [[ -L "$target_dir" || -L "$debug_dir" ]]; then
  echo "开发目录是符号链接，请在它所属的工作区管理缓存。"
  exit 0
fi
if [[ ! -d "$debug_dir" ]]; then
  echo "本工作区开发缓存 0 GiB"
  exit 0
fi

usage=$(du -sk "$debug_dir")
used_kib=${usage%%[[:space:]]*}
awk -v kib="$used_kib" 'BEGIN { printf "本工作区开发缓存 %.2f GiB，清理阈值 8 GiB\n", kib / 1048576 }'
if (( used_kib <= limit_kib )); then
  exit 0
fi
if [[ ${1:-} == --trim ]]; then
  CARGO_BUILD_BUILD_DIR="$target_dir" cargo clean --profile dev --offline --target-dir "$target_dir"
else
  echo "已超出预算，等当前工作区的开发进程和测试结束后运行 pnpm cache:dev --trim。"
fi
