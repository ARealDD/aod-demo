# Tasks

## 1. IN (子查询) 的 testexpr 改写

- [x] 1.1 在 `mutate_qual` 中识别 `ANY` 形式 `SubLink`（含 `IN` 生成的），对其 `testexpr` 调用 `unmask_operator`，`subselect` 仍按子查询层级交给 `datagrant_mutator`；`ALL`/`EXISTS` 等不处理。验证：`C:/Users/zym/pg18dg/pg.sh rebuild` 通过，`SELECT id FROM dg_t WHERE b IN (SELECT b FROM dg_u)` 的 EXPLAIN 显示连接条件作用在原列 b 上（如 `Hash Cond: (dg_t.b = dg_u.b)`）。
- [x] 1.2 在 `datagrant.sql` 增补 IN 子查询用例，覆盖非相关与相关子查询、单层与多层嵌套，并加 `<> ALL(子查询)` 的对照（应不改写）。用开关两态辅助函数逐条比对结果一致；验证：`datagrant` 回归测试通过。

## 2. NOT 之下的改写

- [x] 2.1 让条件改写支持 `NOT p(m(c)) → V_c AND NOT p(c)`（V_c 留在 NOT 外层，见 design.md D1）：在 `mutate_qual` 的 `NOT` 分支识别可改写运算并按此形式产出；不可改写时保持普通遮蔽。验证：`SELECT id FROM dg_t WHERE NOT (b <> 'b1')` 的 EXPLAIN 为 `Index Cond: (b = 'b1')`，`x > 0` 作为 Filter 保留。
- [x] 2.2 在 `datagrant.sql` 增补 NOT 用例，覆盖 V_c 为真、为假、为 NULL 的行，以及 NOT 嵌在 AND/OR 下的组合。用开关两态逐条比对结果一致；验证：`datagrant` 回归测试通过。

## 3. 集成校验

- [x] 3.1 跑 PG 全量回归测试（`env.bat meson test --suite setup --suite regress`），确认全部通过、无 `regression.diffs`；期望输出按 HANDOVER 的 LF 规则更新。
- [x] 3.2 `openspec validate --all --strict` 通过；对照规格"条件改写回原列""不改写的条件""优化不改变结果"三条，确认实现与场景一致。

## Workflow follow-up

- 全量回归通过并经用户确认后 `/opsx:archive` 归档本变更，并把行为摘要同步到 `research/pg-demo/datagrant-cell-design.md` 的相关小节。
- β 组（视图、FROM 子查询、CTE 的输出列）另立变更。
