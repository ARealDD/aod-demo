#!/usr/bin/env bash
#
# 星海通信 · 客户经营分析场景 —— 一键重建
#
# 用法：
#   ./run.sh                 # M 档，seed 42，库名 telecom_demo
#   ./run.sh S               # S 档
#   ./run.sh M 7             # M 档，seed 7
#   ./run.sh L 42 my_db      # L 档，指定库名
#
# 连接参数沿用 libpq 环境变量（PGHOST、PGPORT、PGUSER、PGPASSWORD）。
# 需要 PG 18.6 的 data grant 分支（含身份模型），且当前用户是超级用户。
#
set -euo pipefail

SCALE="${1:-M}"
SEED="${2:-42}"
DB="${3:-telecom_demo}"
PSQL="${PSQL:-psql}"

case "$SCALE" in
  S) CUST=20000 ;;
  M) CUST=105000 ;;
  L) CUST=500000 ;;
  *) echo "unknown scale: $SCALE (use S, M or L)"; exit 1 ;;
esac

DIR="$(cd "$(dirname "$0")" && pwd)"
# the server reads identity/jwks.json: give it a native path (Git Bash on Windows)
SCENARIO_DIR="$DIR"
if command -v cygpath >/dev/null 2>&1; then SCENARIO_DIR="$(cygpath -m "$DIR")"; fi
export PGOPTIONS="-c client_min_messages=warning"

echo "== scale=$SCALE cust=$CUST seed=$SEED db=$DB"

if ! "$PSQL" -d "$DB" -c 'SELECT 1' >/dev/null 2>&1; then
  echo "== creating database $DB"
  createdb "$DB" 2>/dev/null || "$PSQL" -d postgres -c "CREATE DATABASE \"$DB\""
fi

run() {
  echo "== $1"
  "$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$DB" \
    -v cust="$CUST" -v seed="$SEED" -v scenario_dir="$SCENARIO_DIR" -f "$DIR/$1"
}

run 00_schema.sql
run 05_comments.sql
run 10_dimensions.sql
run 20_generate.sql
run 30_legacy.sql
run 25_indexes.sql
run 40_verify.sql
run permissions.sql

echo "== done: $DB"
