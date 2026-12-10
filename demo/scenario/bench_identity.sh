#!/usr/bin/env bash
#
# 星海通信 · 客户经营分析场景 —— 带令牌对照基准
#
# 用法：
#   ./bench_identity.sh [库名] [重复次数] [套件]     # 默认 telecom_demo、10、pairs
#
# 套件：
#   pairs    P1–P6：每对两条查询，结果相同——
#              bare   表属主不带令牌，显式写出角色的数据范围（裸表）；
#              token  以角色的令牌执行，不写范围条件，由 Grant 决定。
#   masking  M1–M6：单元格遮蔽的开销，每项三条查询——
#              raw    表属主执行同一条 SQL，不遮蔽（结果与 token 不同）；
#              hand   表属主手写行过滤与 CASE，结果与 token 相同；
#              token  以角色的令牌执行。
#            M1、M2 重复 N_HEAVY 次（默认 3 × N），其余 N 次。
#            M2 的三个变体在测量前以表属主执行 bench/m2?_pre.sql，临时调整稽核在
#            bill 上的城市金额 Grant；脚本结束时（包括中途失败）执行
#            bench/masking_post.sql 恢复永久配置。
#
# 每一项：先执行一次查询核对结果（同时作为预热），再执行一次
# EXPLAIN (ANALYZE, BUFFERS) 提取计划特征，最后用 pgbench 计时。
# 结果以 Markdown 表输出到标准输出，进度输出到标准错误。
#
# 连接参数沿用 libpq 环境变量（PGHOST、PGPORT 等）。
#   表属主一侧：BARE_USER（默认 $PGUSER，再默认 postgres），应为表属主或超级用户，不带令牌；
#   带令牌一侧：登录账号 telecom_app，令牌从 identity/tokens.psql 读取，
#               经环境变量 PGENDUSERTOKEN 交给 libpq，不出现在命令行中。
# 需要本分支的 psql 与 pgbench（PSQL、PGBENCH 可指定路径）。
#
set -euo pipefail

DB="${1:-telecom_demo}"
N="${2:-10}"
SUITE="${3:-pairs}"
N_HEAVY="${N_HEAVY:-$((N * 3))}"
PSQL="${PSQL:-psql}"
PGBENCH="${PGBENCH:-pgbench}"
BARE_USER="${BARE_USER:-${PGUSER:-postgres}}"
APP_USER="telecom_app"

DIR="$(cd "$(dirname "$0")" && pwd)"
BENCH="$DIR/bench"
TOKENS="$DIR/identity/tokens.psql"

# 编号 → 令牌主体与数据角色
declare -A WHO=( [p1]=e10231 [p2]=e10005 [p3]=e10005 [p4]=e10031 [p5]=e10031 [p6]=e10042
                 [m1a]=v10001 [m1b]=v10001 [m1c]=v10001
                 [m2a]=a10001 [m2b]=a10001 [m2c]=a10001
                 [m3a]=a10001 [m3b]=a10001 [m4a]=a10001
                 [m4b]=q10001 [m5]=q10001 [m6a]=q10001 [m6b]=q10001 )
declare -A ROLE=( [e10231]=dr_sales [e10005]=dr_manager [e10031]=dr_risk [e10042]=dr_analyst
                  [v10001]=dr_netopt [a10001]=dr_audit [q10001]=dr_qa )

case "$SUITE" in
  pairs)   ITEMS="p1 p2 p3 p4 p5 p6"; SIDES="bare token" ;;
  masking) ITEMS="m1a m1b m1c m2a m2b m2c m3a m3b m4a m4b m5 m6a m6b"; SIDES="raw hand token" ;;
  *) echo "unknown suite: $SUITE (use pairs or masking)" >&2; exit 1 ;;
esac

token_of() {
  grep "^.set tok_$1 " "$TOKENS" | cut -d"'" -f2
}

# 以某一侧的身份运行命令：token 一侧用登录账号加令牌，其余用表属主
as_side() {
  local side="$1" item="$2"; shift 2
  if [ "$side" = token ]; then
    PGUSER="$APP_USER" PGENDUSERTOKEN="$(token_of "${WHO[$item]}")" "$@"
  else
    env -u PGENDUSERTOKEN PGUSER="$BARE_USER" "$@"
  fi
}

# 从标准输入读 SQL 执行（经标准输入传递，避免命令行编码问题）
run_sql() {
  as_side "$1" "$2" "$PSQL" -X -q -At -v ON_ERROR_STOP=1 -d "$DB" -f -
}

run_owner_file() {
  env -u PGENDUSERTOKEN PGUSER="$BARE_USER" \
    "$PSQL" -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$1" >/dev/null 2>&1
}

# 查询正文：去掉注释行与末尾分号
query_of() {
  grep -v '^--' "$1" | sed -e 's/;[[:space:]]*$//'
}

# 从 EXPLAIN 输出归纳计划特征
plan_summary() {
  local plan="$1" workers idx sort claim
  workers=$(printf '%s\n' "$plan" | sed -n 's/.*Workers Launched: \([0-9]*\).*/\1/p' | sort -n | tail -1)
  if [ -n "$workers" ] && [ "$workers" -gt 0 ]; then workers="并行 ${workers}"; else workers="串行"; fi
  if printf '%s\n' "$plan" | grep -qE 'Index (Only )?Scan|Bitmap Index Scan'; then idx="索引"; else idx="无索引"; fi
  if printf '%s\n' "$plan" | grep -q 'Sort Key'; then sort="，排序"; else sort=""; fi
  if printf '%s\n' "$plan" | grep -q 'claim_'; then claim="，claim 过滤"; else claim=""; fi
  printf '%s，%s%s%s' "$workers" "$idx" "$sort" "$claim"
}

# 测试项的说明：取 token 文件第二行“测什么：”之后的内容
title_of() {
  sed -n '2s/.*测什么：\(.*\)。$/\1/p' "$1"
}

if [ "$SUITE" = masking ]; then
  trap 'run_owner_file "$BENCH/masking_post.sql" || echo "restore failed: run bench/masking_post.sql" >&2' EXIT
  echo "| 编号 | 角色 | 测什么 | 结果一致 | 原始 (ms) | 手写等价 (ms) | 带令牌 (ms) | 令牌 / 原始 | 令牌 / 手写 | 计划：原始 / 手写 / 带令牌 |"
  echo "|---|---|---|:-:|---:|---:|---:|---:|---:|---|"
else
  echo "| 配对 | 角色 | 行数 | 结果一致 | 裸表 平均 ± 标准差 (ms) | 带令牌 平均 ± 标准差 (ms) | 带令牌 / 裸表 | 裸表计划 | 带令牌计划 |"
  echo "|---|---|---:|:-:|---:|---:|---:|---|---|"
fi

for item in $ITEMS; do
  echo "== $item" >&2
  case "$item" in m1*|m2*) reps="$N_HEAVY" ;; *) reps="$N" ;; esac
  if [ -f "$BENCH/${item}_pre.sql" ]; then
    run_owner_file "$BENCH/${item}_pre.sql"
  fi

  declare -A RES=() AVG=() SD=() PLAN=()
  for side in $SIDES; do
    file="$BENCH/${item}_${side}.sql"
    q="$(query_of "$file")"

    RES[$side]=$(printf "SELECT count(*) || ' ' || md5(coalesce(string_agg(t::text, '|' ORDER BY t::text), '')) FROM (\n%s\n) t;\n" "$q" \
                 | run_sql "$side" "$item")

    plan=$(printf 'EXPLAIN (ANALYZE, BUFFERS)\n%s;\n' "$q" | run_sql "$side" "$item")
    PLAN[$side]=$(plan_summary "$plan")

    out=$(as_side "$side" "$item" "$PGBENCH" -n -c 1 -t "$reps" -P 600 -f "$file" "$DB" 2>&1)
    AVG[$side]=$(printf '%s\n' "$out" | sed -n 's/^latency average = \([0-9.]*\) ms.*/\1/p')
    SD[$side]=$(printf '%s\n' "$out" | sed -n 's/^latency stddev = \([0-9.]*\) ms.*/\1/p')
    if [ -z "${AVG[$side]}" ]; then
      echo "pgbench failed for ${item}_${side}:" >&2
      printf '%s\n' "$out" >&2
      exit 1
    fi
  done

  role="${ROLE[${WHO[$item]}]}"
  if [ "$SUITE" = masking ]; then
    if [ "${RES[hand]}" = "${RES[token]}" ]; then same="是"; else same="**否**"; fi
    r_raw=$(awk -v a="${AVG[token]}" -v b="${AVG[raw]}" 'BEGIN { printf "%.2f", a / b }')
    r_hand=$(awk -v a="${AVG[token]}" -v b="${AVG[hand]}" 'BEGIN { printf "%.2f", a / b }')
    echo "| ${item^^} | \`$role\` | $(title_of "$BENCH/${item}_token.sql") | $same | ${AVG[raw]} ± ${SD[raw]:-0} | ${AVG[hand]} ± ${SD[hand]:-0} | ${AVG[token]} ± ${SD[token]:-0} | $r_raw | $r_hand | ${PLAN[raw]} / ${PLAN[hand]} / ${PLAN[token]} |"
  else
    rows="${RES[bare]%% *}"
    if [ "${RES[bare]}" = "${RES[token]}" ]; then same="是"; else same="**否**（带令牌 ${RES[token]%% *} 行）"; fi
    ratio=$(awk -v a="${AVG[token]}" -v b="${AVG[bare]}" 'BEGIN { if (b > 0) printf "%.2f", a / b; else print "—" }')
    echo "| ${item^^} | \`$role\` | $rows | $same | ${AVG[bare]} ± ${SD[bare]:-0} | ${AVG[token]} ± ${SD[token]:-0} | $ratio | ${PLAN[bare]} | ${PLAN[token]} |"
  fi
  unset RES AVG SD PLAN
done
