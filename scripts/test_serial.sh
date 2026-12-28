#!/usr/bin/env bash
# 分文件串行执行全部测试：一个 *_test.dart 一次 flutter test 进程。
# 根 AGENTS.md 明确禁止无参数全量 flutter test；本脚本把该口径固化为本地/CI
# 同一入口，并把每个文件的完整输出落到日志，失败时在终端打印尾部。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

if [ -n "${FLUTTER_BIN:-}" ] && [ -x "$FLUTTER_BIN" ]; then
  :
elif command -v flutter >/dev/null 2>&1; then
  FLUTTER_BIN="$(command -v flutter)"
elif [ -x "$HOME/liuyang/flutter_3.38.6/bin/flutter" ]; then
  FLUTTER_BIN="$HOME/liuyang/flutter_3.38.6/bin/flutter"
else
  echo "找不到 flutter；请把 Flutter 3.38.6 加入 PATH，或设置 FLUTTER_BIN=/path/to/flutter" >&2
  exit 127
fi

LOG_DIR="${MY_IDE_TEST_LOG_DIR:-/tmp/my_ide_test_logs_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$LOG_DIR"

failed_files=()
passed=0
total=0

run_one() {
  local f="$1"
  local safe_name
  safe_name="$(printf '%s' "$f" | tr '/ ' '__')"
  local log="$LOG_DIR/${safe_name}.log"
  total=$((total + 1))

  echo "=== [$total] $f"
  if "$FLUTTER_BIN" test --reporter compact "$f" >"$log" 2>&1; then
    passed=$((passed + 1))
    echo "PASS $f"
    return 0
  fi

  local code=$?
  failed_files+=("$f")
  echo "FAIL $f (exit=$code, log=$log)"
  tail -n 80 "$log" | tr '\r' '\n' | tail -n 80
  return 1
}

if [ "$#" -gt 0 ]; then
  for f in "$@"; do
    run_one "$f" || true
  done
else
  while IFS= read -r f; do
    run_one "$f" || true
  done < <(find test -name '*_test.dart' | sort)
fi

echo
echo "测试文件：$passed/$total 通过；日志目录：$LOG_DIR"
if [ "${#failed_files[@]}" -gt 0 ]; then
  echo "失败文件："
  printf '  %s\n' "${failed_files[@]}"
  exit 1
fi

echo "全部测试文件通过（分文件串行）"
