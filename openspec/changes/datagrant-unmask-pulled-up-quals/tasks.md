# Tasks

## 1. 规划器改写 pass

- [x] 1.1 在 `subquery_planner` 中 `pull_up_subqueries` 之后、jointree 条件分配之前，新增遍历 jointree（`FromExpr`/`JoinExpr` 的 quals）的 pass，只在 `datagrant_unmask_quals` 开启时运行，只在 AND / OR / NOT 位置下行。对 `p(CASE WHEN V_c THEN c ELSE NULL END, …)` 识别并改写为 `V_c AND p(c, …)`（见 design.md D2/D4）。验证：`C:/Users/zym/pg18dg/pg.sh rebuild` 通过；`SELECT s.id FROM (SELECT * FROM dg_t) s WHERE s.b='b1'` 在 `enable_seqscan=off` 下 EXPLAIN 为基表 `Index Cond: (b = 'b1')`，`x > 0` 作过滤。
- [x] 1.2 改写只作用于受保护关系上的遮蔽 CASE（design.md D1）：校验 CASE 的 THEN 分支 Var 属于启用 Data Grant 的基表、且结构与该列应得遮蔽一致；否则不改写。验证：在未启用 Data Grant 的表上手写同形 CASE 条件，EXPLAIN 显示不被改写。
- [x] 1.3 NOT 之下按 `V_c AND NOT p(c)` 改写，V_c 留在 NOT 外（design.md D3）。验证：经视图/子查询访问且带 NOT 的查询，开关两态逐条比对结果一致。

## 2. 回归测试

- [x] 2.1 在 `datagrant.sql` 增补 security_invoker 视图、FROM 子查询、可内联 CTE 三类访问的 `dg_same` 开关两态用例，覆盖 V_c 为真/假/NULL 的行，以及这些访问下的 NOT；并加对照：物化 CTE（`AS MATERIALIZED`）、未启用 Data Grant 的表上手写同形 CASE（均应不改写但结果一致）。验证：`datagrant` 回归测试逐条 `same:`。
- [x] 2.2 在 `datagrant.sql` 增补 EXPLAIN 展示：视图 / FROM 子查询 / CTE 三类在 `enable_seqscan=off` 下走基表 `Index Cond: (b = 'b1')`，列条件作过滤；物化 CTE 对照仍为遮蔽 CASE 比较。验证：期望输出按 HANDOVER 的 LF 规则更新后 `datagrant` 测试通过。

## 3. 集成校验

- [x] 3.1 跑 PG 全量回归测试（`env.bat meson test --suite setup --suite regress`），确认全部通过、无 `regression.diffs`。
- [x] 3.2 `openspec validate --all --strict` 通过；对照规格"条件改写回原列""不改写的条件""优化不改变结果"三条，确认实现与场景一致。
- [x] 3.3 混合用例验证 OPT-2/OPT-4 与本 pass 不相互干扰：同一查询中既直接访问基表、又经子查询访问同一受保护表，开关两态结果一致且各自走索引。

## Workflow follow-up

- 全量回归通过并经用户确认后 `/opsx:archive` 归档本变更，并把行为摘要同步到 `research/pg-demo/datagrant-cell-design.md` 的 9.1 节（D 类的视图/子查询/CTE 项）。
- 物化 / 递归 CTE 的索引优化留作后续（已入规格"已知限制"）。
