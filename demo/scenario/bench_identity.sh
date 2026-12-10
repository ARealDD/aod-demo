#!/usr/bin/env bash
#
# 星海通信 · 客户经营分析场景 —— 带令牌对照基准
#
# 用法：
#   ./bench_identity.sh [库名] [重复次数]        # 默认 telecom_demo、10
#
# 对 bench/ 下的每个配对（P1–P6）：
#   1. 两侧各执行一次查询，核对行数与结果的 md5（同时作为预热）；
#   2. 两侧各执行一次 EXPLAIN (ANALYZE, BUFFERS)，提取计划特征；
#   3. 两侧各用 pgbench 执行 N 次，取平均延迟与标准差。
# 结果以 Markdown 表输出到标准输出，进度输出到标准错误。
#
# 连接参数沿用 libpq 环境变量（PGHOST、PGPORT 等）。
#   裸表一侧：BARE_USER（默认 $PGUSER，再默认 postgres），应为表属主或超级用户，不带令牌；
#   带令牌一侧：登录账号 telecom_app，令牌从 identity/tokens.psql 读取，
#               经环境变量 PGENDUSERTOKEN 交给 libpq，不出现在命令行中。
# 需要本分支的 psql 与 pgbench（PSQL、PGBENCH 可指定路径）。
#
set -euo pipefail

DB="${1:-telecom_demo}"
N="${2:-10}"
PSQL="${PSQL:-psql}"
PGBENCH="${PGBENCH:-pgbench}"
BARE_USER="${BARE_USER:-${PGUSER:-postgres}}"
APP_USER="telecom_app"

DIR="$(cd "$(dirname "$0")" && pwd)"
BENCH="$DIR/bench"
TOKENS="$DIR/identity/tokens.psql"

# 配对 → 令牌主体
declare -A WHO=( [p1]=e10231 [p2]=e10005 [p3]=e10005 [p4]=e10031 [p5]=e10031 [p6]=e10042 )
declare -A ROLE=( [p1]=dr_sales [p2]=dr_manager [p3]=dr_manager [p4]=dr_risk [p5]=dr_risk [p6]=dr_analyst )

token_of() {
  sed -n "s/^\\\\set tok_$1 '\\(.*\\)'\$/\\1/p" "$TOKENS"
}

# run_sql <side> <pair> ：从标准输入读 SQL，按一侧的身份执行（经标准输入传递，避免命令行编码问题）
run_sql() {
  local side="$1" pair="$2"
  if [ "$side" = bare ]; then
    env -u PGENDUSERTOKEN PGUSER="$BARE_USER" \
      "$PSQL" -X -q -At -v ON_ERROR_STOP=1 -d "$DB" -f -
  else
    PGUSER="$APP_USER" PGENDUSERTOKEN="$(token_of "${WHO[$pair]}")" \
      "$PSQL" -X -q -At -v ON_ERROR_STOP=1 -d "$DB" -f -
  fi
}

run_pgbench() {
  local side="$1" pair="$2" file="$3"
  if [ "$side" = bare ]; then
    env -u PGENDUSERTOKEN PGUSER="$BARE_USER" \
      "$PGBENCH" -n -c 1 -t "$N" -P 600 -f "$file" "$DB" 2>&1
  else
    PGUSER="$APP_USER" PGENDUSERTOKEN="$(token_of "${WHO[$pair]}")" \
      "$PGBENCH" -n -c 1 -t "$N" -P 600 -f "$file" "$DB" 2>&1
  fi
}

# 查询正文：去掉注释行与末尾分号
query_of() {
  grep -v '^--' "$1" | sed -e 's/;[[:space:]]*$//'
}

# 从 EXPLAIN 输出归纳计划特征
plan_summary() {
  local plan="$1" workers idx claim
  workers=$(printf '%s\n' "$plan" | sed -n 's/.*Workers Launched: \([0-9]*\).*/\1/p' | sort -n | tail -1)
  if [ -n "$workers" ] && [ "$workers" -gt 0 ]; then workers="并行 ${workers}"; else workers="串行"; fi
  if printf '%s\n' "$plan" | grep -qE 'Index (Only )?Scan|Bitmap Index Scan'; then idx="索引"; else idx="无索引"; fi
  if printf '%s\n' "$plan" | grep -q 'claim_'; then claim="，claim 过滤"; else claim=""; fi
  printf '%s，%s%s' "$workers" "$idx" "$claim"
}

echo "| 配对 | 角色 | 行数 | 结果一致 | 裸表 平均 ± 标准差 (ms) | 带令牌 平均 ± 标准差 (ms) | 带令牌 / 裸表 | 裸表计划 | 带令牌计划 |"
echo "|---|---|---:|:-:|---:|---:|---:|---|---|"

for pair in p1 p2 p3 p4 p5 p6; do
  echo "== $pair" >&2
  declare -A RES=() AVG=() SD=() PLAN=()
  for side in bare token; do
    file="$BENCH/${pair}_${side}.sql"
    q="$(query_of "$file")"

    RES[$side]=$(printf "SELECT count(*) || ' ' || md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM (\n%s\n) t;\n" "$q" \
                 | run_sql "$side" "$pair")

    plan=$(printf 'EXPLAIN (ANALYZE, BUFFERS)\n%s;\n' "$q" | run_sql "$side" "$pair")
    PLAN[$side]=$(plan_summary "$plan")

    out=$(run_pgbench "$side" "$pair" "$file")
    AVG[$side]=$(printf '%s\n' "$out" | sed -n 's/^latency average = \([0-9.]*\) ms.*/\1/p')
    SD[$side]=$(printf '%s\n' "$out" | sed -n 's/^latency stddev = \([0-9.]*\) ms.*/\1/p')
    if [ -z "${AVG[$side]}" ]; then
      echo "pgbench failed for ${pair}_${side}:" >&2
      printf '%s\n' "$out" >&2
      exit 1
    fi
  done

  rows="${RES[bare]%% *}"
  if [ "${RES[bare]}" = "${RES[token]}" ]; then same="是"; else same="**否**（带令牌 ${RES[token]%% *} 行）"; fi
  ratio=$(awk -v a="${AVG[token]}" -v b="${AVG[bare]}" 'BEGIN { if (b > 0) printf "%.2f", a / b; else print "—" }')

  echo "| ${pair^^} | \`${ROLE[$pair]}\` | $rows | $same | ${AVG[bare]} ± ${SD[bare]:-0} | ${AVG[token]} ± ${SD[token]:-0} | $ratio | ${PLAN[bare]} | ${PLAN[token]} |"
  unset RES AVG SD PLAN
done
